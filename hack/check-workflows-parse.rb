#!/usr/bin/env ruby
# Every file under .github/workflows must be valid YAML, have "on" and "jobs" at the top and no key twice in one mapping.
# GitHub does not run a workflow file it cannot read, and no pull request check shows that, so the lint job checks it here.
#
#   ruby hack/check-workflows-parse.rb               check .github/workflows
#   ruby hack/check-workflows-parse.rb --self-test   planted broken files must be refused, a sound one accepted
require 'psych'
require 'tmpdir'

def duplicate_keys(node, found = [])
  if node.is_a?(Psych::Nodes::Mapping)
    keys = node.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar).map(&:value)
    found.concat(keys.group_by { |k| k }.select { |_, v| v.size > 1 }.keys)
  end
  (node.children || []).each { |c| duplicate_keys(c, found) } if node.respond_to?(:children)
  found
end

# problem(path) is nil for a sound workflow file, otherwise one line saying what is wrong.
def problem(path)
  doc = Psych.parse_file(path)
  root = doc && doc.root
  return 'not a mapping' unless root.is_a?(Psych::Nodes::Mapping)
  keys = root.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar).map(&:value)
  missing = %w[on jobs] - keys
  return "no top-level #{missing.join(' and ')}" unless missing.empty?
  twice = duplicate_keys(root)
  return "key twice in one mapping: #{twice.uniq.join(', ')}" unless twice.empty?
  nil
rescue Psych::SyntaxError => e
  "not valid YAML, line #{e.line} column #{e.column}: #{e.problem}"
end

def check(dir)
  files = Dir.glob(File.join(dir, '*.{yml,yaml}')).sort
  return ["#{dir}: no workflow files found"] if files.empty?
  files.map { |f| (p = problem(f)) && "#{f}: #{p}" }.compact
end

def self_test
  sound = "name: a\non:\n  push:\njobs:\n  j:\n    runs-on: x\n    steps:\n      - name: \"a: b\"\n        run: \"true\"\n"
  planted = {
    'unquoted-colon.yaml' => sound.sub('"a: b"', 'a: b'),
    'no-jobs.yaml' => "name: a\non:\n  push:\n",
    'no-on.yaml' => "name: a\njobs: {}\n",
    'key-twice.yaml' => sound + "    runs-on: y\n",
    'empty.yaml' => ''
  }
  bad = 0
  Dir.mktmpdir do |d|
    planted.merge('sound.yaml' => sound).each do |name, text|
      path = File.join(d, name)
      File.write(path, text)
      found = problem(path)
      ok = name == 'sound.yaml' ? found.nil? : !found.nil?
      bad += 1 unless ok
      puts "#{ok ? 'PASS' : 'FAIL'} #{name}: #{found || 'accepted'}"
    end
  end
  exit(bad.zero? ? 0 : 1)
end

self_test if ARGV.first == '--self-test'
dir = ARGV.first || '.github/workflows'
errors = check(dir)
errors.each { |e| puts "::error::#{e}" }
puts "#{Dir.glob(File.join(dir, '*.{yml,yaml}')).size} workflow files read, #{errors.size} refused"
exit(errors.empty? ? 0 : 1)
