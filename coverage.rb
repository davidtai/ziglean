# Measure compiler-emitted Zig lines in Debug builds. Requires Zig 0.17.1.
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
    elsif source == 'quicksilver.zig'
      host = 'fixtures/host.zig'
      ref = 'fixtures/reference.zig'
      check.call([host,d,ref],true)
      abort 'missing ordered cast' unless File.read("#{d}/Host.lean").include?('(op.mul w (op.T (op.mul x inv)))')
      abort 'missing guard' unless File.read("#{d}/GeneratedAlias.lean").include?('def pair')
      check.call([host,d,'--zean'],true)
      abort 'missing export' unless File.read("#{d}/pilot.zig").include?('export fn supportsFullNax')
      invalid = "#{d}/invalid.zig"
      File.write(invalid,File.read(host).sub('i + 1..','i + 2..'))
      _,err = check.call([invalid,d,ref],false)
      abort 'accepted changed traversal' unless err.include?('unreviewed replay traversal')
      File.write(invalid,File.read(ref).sub('x * inv','x * other'))
      _,err = check.call([host,d,invalid],false)
      abort 'accepted unknown input' unless err.include?('UnknownRmsInput')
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
