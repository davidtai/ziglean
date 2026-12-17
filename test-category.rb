require_relative 'category'
require 'open3'
require 'tmpdir'

abort 'extension' unless ZigLean::EXTENSION == '.zig'
{
  'if_simple'=>'branch', 'while_cont'=>'loop', 'slice_open'=>'bounds',
  'array_init_dot'=>'initialization', 'bool_and'=>'predicate', 'assign_add'=>'arithmetic',
  'assign'=>'assignment', 'builtin_call_two'=>'call', 'call'=>'call',
  'return'=>'control', 'fn_decl'=>nil, 'future_kind'=>'unknown'
}.each do |kind, expected|
  abort kind unless ZigLean.category(kind, nil) == expected
end
abort 'checkedCast' unless ZigLean.classify('call', nil, 'checkedCast(x)') == 'cast'
abort '@as' unless ZigLean.classify('builtin_call', nil, '@as(u32, x)') == 'cast'
abort '@truncate' unless ZigLean.classify('builtin_call', nil, '@truncate(x)') == 'cast'
abort '@intCast' unless ZigLean.classify('builtin_call', nil, '@intCast(x)') == 'cast'
abort 'plain call' unless ZigLean.classify('call', nil, 'compute(x)') == 'call'
abort 'non-call' unless ZigLean.classify('bool_and', nil, 'a and b') == 'predicate'

Dir.mktmpdir do |d|
  src = "#{d}/in.zig"
  out = "#{d}/out.zig"
  File.write(src, "const x = a + b;\n")
  mutate = File.join(__dir__, 'mutate.sh')
  _, err, st = Open3.capture3('bash', mutate, src, 'a + b', 'b + a', out)
  abort err unless st.success? && File.read(out) == "const x = b + a;\n"
  _, _, bad = Open3.capture3('bash', mutate, src, 'absent', 'other', out)
  abort 'expected missing mutation site failure' if bad.success?
end
