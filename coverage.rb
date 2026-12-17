# Measure compiler-emitted Zig lines in Debug builds. Requires Zig 0.17.1.
require 'json'
require 'tmpdir'
require 'open3'
require 'set'
Dir.chdir(__dir__)
def run(*cmd)
  system(*cmd) || abort("failed: #{cmd.join(' ')}")
end

def instrument(ir, source)
  data = File.read(ir)
  files = {}
  data.scan(/^!(\d+) = !DIFile\(filename: "([^"]+)", directory: "([^"]*)"/) do |id, path, dir|
    files[id] = true if File.expand_path(path,dir) == File.expand_path(source)
  end
  abort "no debug file for #{source}" if files.empty?
  scopes = {}
  data.scan(/^!(\d+) = (?:distinct )?!DI(?:Subprogram|LexicalBlock(?:File)?)\(.*?file: !(\d+)/) do |id,file|
    scopes[id] = true if files[file]
  end
  lines = {}
  data.scan(/^!(\d+) = !DILocation\(line: (\d+), .*?scope: !(\d+)/) do |id,line,scope|
    lines[id] = line.to_i if scopes[scope] && line.to_i > 0
  end
  emitted = Set.new
  File.open(ir,'w') do |out|
    # LLVM puts the location after the closing bracket of a switch.
    data.gsub!(/^  switch [^\n]*\[\n[^\]]*\], !dbg !\d+/) { |inst| inst.tr("\n"," ") }
    data.each_line do |ins|
      id = ins[/!dbg !(\d+)/,1]
      if lines[id] && ins.start_with?('  ') && !ins.include?(' = phi ')
        emitted << lines[id]
        out.puts "  call void @ql_line(i32 #{lines[id]})"
      end
      out.write(ins)
    end
    out.puts 'declare void @ql_line(i32)'
  end
  abort "empty inventory for #{source}" if emitted.empty?
  emitted
end

Dir.mktmpdir do |d|
  File.write("#{d}/trace.c", <<~C)
    #include <stdio.h>
    void ql_line(unsigned n) {
      static unsigned char seen[65536];
      if(n < sizeof seen && !seen[n]) {
        seen[n]=1;
        fprintf(stderr,"QL_LINE %u\\n",n);
      }
    }
  C
  Dir['*.zig'].reject { |f| f == 'tests.zig' }.each do |source|
    ir = "#{d}/program.ll"
    exe = "#{d}/program"
    cmd = source == 'root.zig' ? ['test','tests.zig'] : ['build-exe',source]
    run('zig',*cmd,'-fllvm','-fno-emit-bin',"-femit-llvm-ir=#{ir}")
    emitted = instrument(ir,source)
    run('zig','build-exe',ir,"#{d}/trace.c",'-lc','-fcompiler-rt',"-femit-bin=#{exe}")
    hit = Set.new
    check = lambda do |args, success|
      out,err,status = Open3.capture3(exe,*args)
      abort err unless status.success? == success
      hit.merge(err.scan(/QL_LINE (\d+)$/).flatten.map(&:to_i))
      [out,err]
    end
    if source == 'root.zig'
      check.call([],true)
    elsif source == 'extract.zig'
      main_src = "#{d}/main.zig"
      ref_src = "#{d}/ref.zig"
      spec_path = "#{d}/spec.json"
      File.write(main_src, <<~ZIG)
        inline fn ceilDiv(a: u32, b: u32) u32 {
            return (a + b - 1) / b;
        }
        fn checkGuard(a: bool, b: bool, c: bool) bool {
            for (0..4) |i| {
                _ = i;
                if (a and b) { return true; }
                if (a) { if (c) { return true; } }
            }
            return false;
        }
        fn elseGuard(a: bool, c: bool) bool {
            if (a) { _ = c; } else { if (c) return true; }
            return false;
        }
        fn pickThreads(params: []const u32) u32 {
            const size = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128;
            return size;
        }
        fn schedule() void {
            const shifts = [_]u8{ 3, 5, 7 };
            _ = shifts;
        }
        fn tracked() void {}
        pub fn sampleExport(x: u32) u32 { return x + 1; }
        fn hiddenExport(x: u32) u32 { return x; }
      ZIG
      File.write(ref_src, <<~ZIG)
        pub fn weighted(w: f32, x: f32, inv: f32) f32 {
            return w * conv.toF32(conv.toF16(x * inv));
        }
      ZIG
      # Notes for the four VL-C1 rows (X01-X04). On the previous extractor
      # each of the X03/X04 mutations succeeded silently, and the X01/X02
      # mutations were only caught if the string skeleton matched. The new
      # tests assert the fail-closed unverified() diagnostics below.
      spec = {
        lean_output: 'Out.lean',
        sites_output: 'Out.tsv',
        spans_output: 'Out.spans',
        steps: [
          {
            kind: 'guards',
            unit: 'main',
            function: 'checkGuard',
            output: 'Guards.lean',
            header: "namespace Demo\n",
            footer: "end Demo\n",
            specs: ['first (a b', 'second (a c'],
            site_names: ['first', 'second'],
            atoms: [
              { from: 'a', to: 'a' },
              { from: 'b', to: 'b' },
              { from: 'c', to: 'c' }
            ]
          },
          {
            kind: 'guards',
            unit: 'main',
            function: 'elseGuard',
            output: 'Else.lean',
            header: "namespace Demo\n",
            footer: "end Demo\n",
            specs: ['negated (c'],
            site_names: ['negated'],
            atoms: [
              { from: 'a', to: 'a' },
              { from: 'c', to: 'c' }
            ]
          },
          {
            kind: 'dispatch_ceil_mul',
            unit: 'main',
            function: 'pickThreads',
            binding: 'size',
            param: 'params[0]',
            callee: 'ceilDiv',
            name: 'threads',
            arg: 'w'
          },
          {
            kind: 'numbers',
            unit: 'main',
            function: 'schedule',
            binding: 'shifts',
            name: 'shifts'
          },
          {
            kind: 'single_return_arith',
            unit: 'ref',
            function: 'weighted',
            name: 'scale',
            args: 'w x inv',
            leaves: [
              { from: 'w', to: 'w' },
              { from: 'x', to: 'x' },
              { from: 'inv', to: 'inv' }
            ],
            unary_chains: [
              { callees: ['other.cast'], field: 'X' },
              { callees: ['conv.toF32', 'conv.toF16'], field: 'T' }
            ]
          }
        ]
      }
      File.write(spec_path, JSON.generate(spec))
      check.call([spec_path, d, "main=#{main_src}", "ref=#{ref_src}"], true)
      out_lean = File.read("#{d}/Out.lean")
      abort 'missing dispatch' unless out_lean.include?('def threads (w : Nat) := if w ≤ 256 then (w + 31) / 32 * 8 else 128')
      abort 'missing shifts' unless out_lean.include?('def shifts : List Nat := [3, 5, 7]')
      abort 'missing scale' unless out_lean.include?('def scale (op : Arithmetic α) (w x inv : α) := (op.mul w (op.T (op.mul x inv)))')
      abort 'missing guard' unless File.read("#{d}/Guards.lean").include?('def first (a b : Bool) : Bool := (a && b)')
      abort 'missing negated else guard' unless File.read("#{d}/Else.lean").include?('def negated (c : Bool) : Bool := ((!a) && c)')
      check.call(['--export-fn', main_src, 'sampleExport', "#{d}/pilot.zig"], true)
      abort 'missing export' unless File.read("#{d}/pilot.zig").include?('export fn sampleExport')
      _, err = check.call(['--export-fn', main_src, 'hiddenExport', "#{d}/pilot.zig"], false)
      abort 'accepted non-pub export' unless err.include?('expected public function')

      # X01: unbraced guards are modelled and emitted; unmodeled branches fail closed.
      unbraced = "#{d}/unbraced.zig"
      File.write(unbraced, <<~ZIG)
        fn unbracedGuard(a: bool, b: bool) bool {
            if (a) return true;
            if (!b) { return true; }
            return false;
        }
      ZIG
      unbraced_spec = {
        lean_output: '',
        steps: [{
          kind: 'guards',
          unit: 'main',
          function: 'unbracedGuard',
          output: 'Unbraced.lean',
          specs: ['u1 (a', 'u2 (b'],
          site_names: ['u1', 'u2'],
          atoms: [{ from: 'a', to: 'a' }, { from: 'b', to: 'b' }]
        }]
      }
      File.write("#{d}/unbraced.json", JSON.generate(unbraced_spec))
      check.call(["#{d}/unbraced.json", d, "main=#{unbraced}"], true)
      unbraced_lean = File.read("#{d}/Unbraced.lean")
      abort 'missing unbraced guard' unless unbraced_lean.include?('def u1 (a : Bool) : Bool := a')
      abort 'missing negated guard' unless unbraced_lean.include?('def u2 (b : Bool) : Bool := (!b)')
      changed = "#{d}/unbraced_changed.zig"
      File.write(changed, File.read(unbraced).sub('if (a) return true;', 'if (a) { return true; } else { _ = b; }'))
      _, err = check.call(["#{d}/unbraced.json", d, "main=#{changed}"], false)
      abort 'accepted unmodeled else branch' unless err.include?('unverified(')

      # X02: extra control flow is rejected instead of pasted past a skeleton.
      invalid = "#{d}/invalid.zig"
      File.write(invalid, File.read(main_src).sub('0..4', '1..4'))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted changed loop range' unless err.include?('unverified(for_range, ')
      File.write(invalid, File.read(main_src).sub('_ = i;', "_ = i;\n        continue;"))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted inserted continue' unless err.include?('unverified(continue, ')

      # X03: ceilDiv must actually implement ceiling division.
      File.write(invalid, File.read(main_src).sub('return (a + b - 1) / b;', 'return a / b;'))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted fake ceilDiv' unless err.include?('unverified(callee_body_mismatch, ')

      # X04: mutable or mutated initializer bindings are rejected.
      File.write(invalid, File.read(main_src).sub('const shifts = [_]u8{ 3, 5, 7 };', 'var shifts = [_]u8{ 3, 5, 7 };'))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted var binding' unless err.include?('unverified(mutable_binding, ')
      File.write(invalid, File.read(main_src).sub('const shifts = [_]u8{ 3, 5, 7 };', "const shifts = [_]u8{ 3, 5, 7 };\n    shifts[0] = 7;"))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted mutated binding' unless err.include?('unverified(mutable_binding, ')
      File.write(invalid, File.read(main_src).sub('const size = if (params[0] <= 256)', 'var size = if (params[0] <= 256)'))
      _, err = check.call([spec_path, d, "main=#{invalid}", "ref=#{ref_src}"], false)
      abort 'accepted var dispatch binding' unless err.include?('unverified(mutable_binding, ')

      File.write(invalid, File.read(ref_src).sub('x * inv', 'x * other'))
      _, err = check.call([spec_path, d, "main=#{main_src}", "ref=#{invalid}"], false)
      abort 'accepted unknown leaf' unless err.include?('unverified(identifier, ')
      File.write(invalid, File.read(ref_src).sub('conv.toF32(conv.toF16(x * inv))', 'unknownCall(x * inv)'))
      _, err = check.call([spec_path, d, "main=#{main_src}", "ref=#{invalid}"], false)
      abort 'accepted unknown call' unless err.include?('unverified(call_one, ')

      # VL-C1 soundness: span-only steps are deleted and empty chain fields fail closed.
      span_spec = spec.merge(steps: [{ kind: 'span', unit: 'main', function: 'tracked' }])
      File.write("#{d}/span.json", JSON.generate(span_spec))
      _, err = check.call(["#{d}/span.json", d, "main=#{main_src}", "ref=#{ref_src}"], false)
      abort 'accepted span-only step' unless err.include?('UnknownStepKind')
      empty_field_spec = spec.merge(steps: [{
        kind: 'single_return_arith',
        unit: 'ref',
        function: 'weighted',
        name: 'scale',
        args: 'w x inv',
        leaves: [{ from: 'w', to: 'w' }, { from: 'x', to: 'x' }, { from: 'inv', to: 'inv' }],
        unary_chains: [{ callees: ['conv.toF32'], field: '' }]
      }])
      File.write("#{d}/empty_field.json", JSON.generate(empty_field_spec))
      _, err = check.call(["#{d}/empty_field.json", d, "main=#{main_src}", "ref=#{ref_src}"], false)
      abort 'accepted empty chain field' unless err.include?('unverified(empty_chain_field, ')
    elsif source == 'inspect.zig'
      abi_src = "#{d}/abi.zig"
      File.write(abi_src, <<~'ZIG')
        pub fn demo_add(res: *Arr, a: const_arr, b: ?*const u8) callconv(.c) c_int { return 0; }
        export fn demo_free(a: Arr) callconv(.c) void {}
        fn internal_helper(x: Arr) void { _ = demo_free(x); }
        pub const exports = [_][]const u8{ "demo_add", "demo_free" };
        test "calls \"quoted\"\nhelper" {
            const x = m.demo_add(0, 0, 0);
            internal_helper(x);
        }
      ZIG
      out, = check.call(['--abi-fns', '--prefix', 'demo_', abi_src], true)
      rows = out.lines.map { |l| JSON.parse(l) }
      abort 'abi count' unless rows.size == 2
      abort 'abi sig' unless rows[0]['sig'] == 'fn(*Arr, const_arr, ?*const u8) callconv(.c) c_int' && rows[0]['pub'] == true
      abort 'abi export' unless rows[1]['export'] == true && rows[1]['callconv'] == 'c'
      out, = check.call(['--string-list', abi_src, 'exports'], true)
      abort 'string-list' unless out == "demo_add\ndemo_free\n"
      out, = check.call(['--calls', '--prefix', 'demo_', abi_src], true)
      crows = out.lines.map { |l| JSON.parse(l) }
      trow = crows.find { |r| r['kind'] == 'test' }
      abort 'transitive test calls' unless trow && trow['calls'] == ['demo_add', 'demo_free']
      check.call(['--string-list', abi_src, 'missing'], false)
      calls_src = "#{d}/calls.zig"
      File.write(calls_src, <<~'ZIG')
        const qs = @import("qs");
        const op_alias = qs.mlx.mlx_new_op;
        const field_alias = @field(qs.mlx, "mlx_field");
        const ptr_alias = &qs.mlx.mlx_ptr;
        const direct_top = qs.mlx.mlx_top();
        const alias_top = op_alias();
        const ptr_param: ?*anyopaque = null;
        const direct_ptr = mlx_c_fn;
        const direct_name = mlx_c_sym;
        comptime {
            qs.mlx.mlx_comptime();
        }
        fn helper() void {}
        fn use(x: u32, cb: ?*const fn () void, arr: []const *const fn () void) void {
            const op = qs.mlx.mlx_new_op;
            op();
            var vop = qs.mlx.mlx_new_op;
            vop = qs.mlx.mlx_other;
            vop();
            const amb = if (x == 0) qs.mlx.mlx_a else qs.mlx.mlx_b;
            amb();
            @field(qs.mlx, "mlx_new_op")();
            @field(qs.mlx, dynamic())();
            @call(.auto, qs.mlx.mlx_new_op, .{ x });
            @call(.auto, op, .{ x });
            @call(.auto, cb, .{ x });
            @call(.auto, @field(qs.mlx, "mlx_fn"), .{ x });
            @call(.auto, @field(qs.mlx, dyn()), .{ x });
            @call(.auto, helper, .{});
            @call(.auto, unknown, .{});
            cb();
            arr[0]();
            qs.mlx.mlx_plain();
            mlx_direct();
            mlx_fieldless();
            helper();
            const fp = qs.mlx.mlx_val;
            _ = fp;
            const pt = &qs.mlx.mlx_val2;
            _ = pt;
            _ = qs.mlx.mlx_x[0];
            _ = .{ .a = x, .b = x };
            const from_param = x;
            _ = from_param;
            _ = x;
        }
        extern fn mlx_c_fn() void;
        extern fn mlx_fieldless() void;
        fn uses(deep: bool) void {
            for (0..2) |i| {
                _ = i;
                if (deep) {
                    mlx_direct();
                } else {
                    helper();
                }
            }
            const fa = field_alias;
            fa();
            _ = direct_ptr;
            _ = direct_name;
            const str = "mlx_str";
            _ = str;
            _ = x;
        }
        pub const Container = struct {
            const inner_top = qs.mlx.mlx_inner_top();
            var inner_mut = mlx_inner_mut;
            fn innerFn() void {
                qs.mlx.mlx_inner_fn();
            }
            test "inner test" {
                qs.mlx.mlx_inner_test();
            }
        };
        pub const Named = enum {
            a,
            b,
            fn f() void {
                qs.mlx.mlx_named_fn();
            }
        };
        pub const Alias = union {
            a: u32,
            const aliased = qs.mlx.mlx_alias();
        };
      ZIG
      out, = check.call(['--calls', '--prefix', 'mlx_', calls_src], true)
      jrows = out.lines.map { |l| JSON.parse(l) }
      by_name = jrows.to_h { |r| [[r['kind'], r['name']], r] }
      abort "missing init op_alias #{by_name.keys.inspect}" unless by_name[['init', 'op_alias']] && by_name[['init', 'op_alias']]['calls'] == ['mlx_new_op']
      abort 'missing init field_alias' unless by_name[['init', 'field_alias']] && by_name[['init', 'field_alias']]['calls'] == ['mlx_field']
      abort 'missing init ptr_alias' unless by_name[['init', 'ptr_alias']] && by_name[['init', 'ptr_alias']]['calls'] == ['mlx_ptr']
      abort 'missing init direct_top' unless by_name[['init', 'direct_top']] && by_name[['init', 'direct_top']]['calls'] == ['mlx_top']
      abort 'missing init alias_top' unless by_name[['init', 'alias_top']] && by_name[['init', 'alias_top']]['calls'] == ['mlx_new_op']
      abort 'missing init direct_ptr' unless by_name[['init', 'direct_ptr']] && by_name[['init', 'direct_ptr']]['calls'] == ['mlx_c_fn']
      abort 'missing init direct_name' unless by_name[['init', 'direct_name']] && by_name[['init', 'direct_name']]['calls'] == ['mlx_c_sym']
      abort 'missing init comptime' unless by_name[['init', '<comptime>']] && by_name[['init', '<comptime>']]['calls'] == ['mlx_comptime']
      urow = by_name[['fn', 'use']]
      abort 'missing use row' unless urow
      abort "use calls #{urow['calls'].inspect}" unless %w[mlx_a mlx_b mlx_fn mlx_new_op mlx_other mlx_plain mlx_val mlx_val2 mlx_x].all? { |s| urow['calls'].include?(s) }
      abort 'missing mlx_direct in use' unless urow['calls'].include?('mlx_direct')
      kinds = urow['unresolved'].map { |u| u['kind'] }
      abort "missing unresolved alias #{urow['unresolved'].inspect}" unless urow['unresolved'].any? { |u| u['kind'] == 'unresolved_alias' && u['expr'] == 'vop' }
      abort 'missing indirect call' unless urow['unresolved'].any? { |u| u['kind'] == 'indirect_call' && u['expr'] == 'arr[0]' }
      abort 'missing dynamic field' unless urow['unresolved'].any? { |u| u['kind'] == 'dynamic_field' && u['expr'].include?('dynamic()') }
      abort 'missing builtin call' unless urow['unresolved'].any? { |u| u['kind'] == 'builtin_call' && u['expr'] == 'cb' }
      abort 'missing unknown call' unless urow['unresolved'].any? { |u| u['kind'] == 'builtin_call' && u['expr'] == 'unknown' }
      abort 'missing param indirect call' unless urow['unresolved'].any? { |u| u['kind'] == 'indirect_call' && u['expr'] == 'cb' }
      abort 'missing ambiguous alias' unless urow['unresolved'].any? { |u| u['kind'] == 'indirect_call' && u['expr'] == 'amb' }
      srow = by_name[['fn', 'uses']]
      abort 'missing uses row' unless srow
      abort 'missing uses direct call' unless srow['calls'].include?('mlx_direct')
      abort 'missing uses field alias' unless srow['calls'].include?('mlx_field')
      abort 'missing container inner_top' unless by_name[['init', 'inner_top']] && by_name[['init', 'inner_top']]['calls'] == ['mlx_inner_top']
      abort 'missing container inner_mut' unless by_name[['init', 'inner_mut']] && by_name[['init', 'inner_mut']]['calls'] == ['mlx_inner_mut']
      abort 'missing container verbatim aliased' unless by_name[['init', 'aliased']] && by_name[['init', 'aliased']]['calls'] == ['mlx_alias']
      unmatched = jrows.any? { |r| r['calls'].empty? && r['unresolved'].empty? }
      abort 'empty record emitted' if unmatched
    else
      file = "#{d}/fixture.zig"
      File.write(file, 'const x = a and b;')
      out, = check.call([file],true)
      abort 'wrong span' unless out.lines.map(&:chomp).include?([file,10,17,'bool_and'].join("\t"))
      File.write(file, 'const = ;')
      _,err = check.call([file],false)
      abort 'expected parse failure' unless err.include?('invalid Zig source')
    end
    printf "%s: %d/%d (%.2f%%), missed %s\n",source,hit.size,emitted.size,100.0*hit.size/emitted.size,(emitted-hit).to_a.inspect
    abort 'below 95% line coverage' if hit.size*100 < emitted.size*95
  end
end
