require_relative 'category'
module ZigLean
  EXTENSION = '.zig'
  def self.sources
    Dir['src/**/*.zig']
  end
  def self.source_path(file)
    { 'mlx.zig'=>'src/mlx_compat/mlx.zig', 'rms_reference.zig'=>'src/rms_reference.zig' }.fetch(file)
  end
  def self.classify(kind, op, text)
    group = category(kind, op)
    return group unless group == 'call'
    return 'cast' if text.split('(',2).first.to_s.match?(/Cast$|^@as$|^@truncate$/)
    group
  end
end
