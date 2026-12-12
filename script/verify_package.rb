# frozen_string_literal: true

require "rubygems/package"
require "tmpdir"
require "rbconfig"
require "fileutils"
require "digest"
require_relative "../lib/vxlan/dependencies"

# 仅验证发布文件与解析后的依赖，避免从工作区加载代码。
artifact = File.expand_path(ARGV.fetch(0))
connector_artifact = ARGV[1] && File.expand_path(ARGV[1])
expect_artifact = ARGV[2] && File.expand_path(ARGV[2])
runner_artifact = ARGV[3] && File.expand_path(ARGV[3])
cli_artifact = ARGV[4] && File.expand_path(ARGV[4])
candidates = { "net-connector" => connector_artifact, "expect-pty" => expect_artifact,
  "ctx_runner" => runner_artifact, "ctx_cli" => cli_artifact }.compact
ARGV.drop(5).each do |path|
  name = Gem::Package.new(path).spec.name
  abort "Unexpected parsing dependency" unless %w[ctx_parser ctx_driver].include?(name)
  abort "Duplicate parsing dependency: #{name}" if candidates.key?(name)
  candidates[name] = File.expand_path(path)
end
candidate_specs = candidates.to_h do |name, path|
  candidate = Gem::Package.new(path).spec
  abort "Unexpected #{name} candidate" unless candidate.name == name
  [ name, candidate ]
end
runner_spec = candidate_specs["ctx_runner"]
connector_dependency = Gem::Dependency.new("net-connector", *Vxlan::Dependencies::NET_CONNECTOR)
spec = Gem::Package.new(artifact).spec
abort "Unexpected package" unless spec.name == "vxlan"
abort "Missing CLI guide" unless spec.files.include?("bin/README.md")
abort "Local bin configuration packaged" if spec.files.any? { |path| path.start_with?("bin/") && !%w[bin/vxlan bin/README.md].include?(path) }
abort "Legacy implementation packaged" if spec.files.any? { |path| path.start_with?("examples/support/") }
abort "Unexpected package contents" if spec.files.any? { |path| path.start_with?("spec/", "test/", "storage/", "tmp/") || path.end_with?(".log", ".gem") }
# 显式候选必须离线求解整个依赖树；普通 CI 仍可验证已发布版本。
local = candidates.any? || ENV["VXLAN_VERIFY_LOCAL"] == "1"
local_dependencies = {}
if local
  pending = [ connector_dependency, *spec.runtime_dependencies ]
  selected = {}
  until pending.empty?
    dependency = pending.shift
    name = dependency.name
    if selected.key?(name)
      abort "Conflicting local dependency: #{name}" unless dependency.matches_spec?(selected.fetch(name))
      next
    end
    package = candidate_specs[name]
    unless package
      available = Gem::Specification.find_all_by_name(name, dependency.requirement)
      package = available.find(&:default_gem?) || available.find { |entry| entry.base_dir == Gem.dir } || available.first
    end
    abort "Missing or incompatible local dependency: #{name}" unless package && dependency.matches_spec?(package)
    selected[name] = package
    unless package.default_gem?
      cache = candidates.fetch(name) { package.cache_file }
      abort "Missing dependency cache: #{name}" unless File.file?(cache)
      local_dependencies[package.file_name] = cache
    end
    pending.concat(package.runtime_dependencies)
  end
end

Dir.mktmpdir("gem-install-") do |home|
  env = ENV.to_h.keys.grep(/\A(?:BUNDLE_|BUNDLER_|RUBY|CTX_|VXLAN_|NC_|ND_)/).to_h { |key| [ key, nil ] }
  env.merge!("GEM_HOME" => home, "GEM_PATH" => home, "RUBYOPT" => nil, "RUBYLIB" => nil, "HOME" => File.join(home, "user"), "XDG_CONFIG_HOME" => File.join(home, "config"))
  local_dependencies.each { |name, path| FileUtils.cp(path, File.join(home, name)) }
  ruby = RbConfig.ruby
  flags = local ? [ "--local", "--no-document" ] : [ "--no-document" ]
  [ cli_artifact, runner_artifact, artifact ].compact.each do |path|
    system(env, ruby, "-S", "gem", "install", path, *flags, chdir: home, exception: true)
  end
  activation = runner_spec ? "gem #{runner_spec.name.inspect}, #{"= #{runner_spec.version}".inspect}" : ""
  check = <<~RUBY
    #{activation}
    require "vxlan"
    require "vxlan/dependencies"
    abort "Inconsistent connector requirement" unless Vxlan::Dependencies::NET_CONNECTOR == #{Vxlan::Dependencies::NET_CONNECTOR.inspect}
    abort "Optional connector installed before offline smoke tests" if Gem::Specification.find_all_by_name("net-connector").any?
    require "rbconfig"
    abort "Unexpected Rails dependency" if defined?(Rails)
    loaded = Gem.loaded_specs.fetch("vxlan")
    abort "Loaded checkout instead of package" unless File.realpath(loaded.full_gem_path).start_with?(File.realpath(ENV.fetch("GEM_HOME")) + "/")
    abort "Version mismatch" unless loaded.version.to_s == #{spec.version.to_s.inspect}
    abort "Unexpected connector dependency" if loaded.runtime_dependencies.any? { |dependency| %w[net-connector dotenv].include?(dependency.name) }
    abort "Missing installed CLI guide" unless File.file?(File.join(loaded.full_gem_path, "bin/README.md"))
    abort "Missing executable" unless loaded.executables == [ "vxlan" ]
    change = { "kind" => "svi_gateway_add", "vlan" => 8, "vni" => 10008, "vrf" => "tenant", "address" => "192.0.2.1/24" }
    plan = Vxlan::ChangePlan.build(change)
    before = { "vlan_vnis" => { "8" => 10008 }, "interfaces" => { "Vlan8" => { "vrf" => "tenant", "anycast" => true, "addresses" => [] } } }
    after = { "vlan_vnis" => { "8" => 10008 }, "interfaces" => { "Vlan8" => { "vrf" => "tenant", "anycast" => true, "addresses" => [ "192.0.2.1/24" ] } } }
    change["address"] = "198.51.100.1/24"
    abort "Invalid installed business plan" unless plan.frozen? && plan.to_h.frozen? && plan.commands.frozen? &&
      plan.commands == [ "configure terminal", "interface Vlan8", "  ip address 192.0.2.1/24", "end" ] &&
      plan.eligible?(before) && plan.satisfied?(after, before: before)
    require "fileutils"
    FileUtils.chmod_R("a-w", loaded.full_gem_path)
    command = File.join(ENV.fetch("GEM_HOME"), "bin/vxlan")
    system(command, "--help", exception: true)
    system(command, "--version", exception: true)
    system(command, "review", "--help", exception: true)
    system(command, "apply", "--help", exception: true)
    require "json"
    FileUtils.mkdir_p("saved/evidence")
    File.write("saved/evidence/leaf.json", JSON.generate(schema_version: 4, kind: "collection", target: { name: "LEAF", host: "192.0.2.1", platform: "cisco_nxos" }, status: "failed", snapshot: nil))
    system(command, "review", "--batch", "saved", "--output", "reviews", exception: true)
    abort "Missing installed review artifacts" unless Dir["reviews/*/devices/*.txt"].size == 1
    review_root = Dir["reviews/*"].fetch(0)
    manifest = JSON.parse(File.read(File.join(review_root, "summary.json")))
    abort "Unexpected review layout" unless manifest["layout_version"] == 3 && manifest["reports"].all? { |entry| entry["report"].nil? || File.file?(File.join(review_root, entry["report"])) }
    abort "Redundant empty sidecars" unless Dir[File.join(review_root, "**", "*.cfg")].empty? && Dir[File.join(review_root, "**", "*.cli")].empty?
    abort "Unexpected Markdown" unless Dir[File.join(review_root, "**", "*.md")].empty?
    require "digest"
    plan_file = File.join(review_root, "plan.json")
    abort "Invalid plan checksum" unless File.read(plan_file + ".sha256").strip == Digest::SHA256.file(plan_file).hexdigest
    abort "Missing audit" unless JSON.parse(File.read(plan_file))["audits"].size == 1

    system(command, "parse", "--help-all", exception: true)
    File.write("ospf.txt", "Total number of neighbors: 0\\n")
    system(command, "parse", "--dimension", "ospf_neighbors", "--complete", "--json", "--file", "ospf.txt", exception: true)
    # 离线入口验证后再安装共享配置/联网可选依赖。
    expect_package = #{expect_artifact.inspect}
    system(RbConfig.ruby, "-S", "gem", "install", expect_package, "--local", "--no-document", exception: true) if expect_package
    connector_package = #{connector_artifact.inspect}
    installation = connector_package ? [ connector_package ] : [ "net-connector", "--version", Vxlan::Dependencies::NET_CONNECTOR.join(", ") ]
    system(RbConfig.ruby, "-S", "gem", "install", *installation, *#{flags.inspect}, exception: true)
    system(command, "collect", "--help-all", exception: true)
    system(command, "collect", "--init", "--non-interactive", exception: true)
    config = File.join(ENV.fetch("XDG_CONFIG_HOME"), "net-connector/vxlan.yml")
    env_file = File.join(ENV.fetch("XDG_CONFIG_HOME"), "net-connector/.env")
    abort "Config missing" unless File.file?(config) && File.file?(env_file)
    abort "Initialization wrote into cwd" if File.exist?("vxlan.yml") || File.exist?(".env")
    abort "Unsafe config permissions" unless File.stat(config).mode & 0o777 == 0o600
    require "yaml"
    File.write(config, YAML.dump("devices" => [ { "host" => "192.0.2.10" } ]))
    system(command, "collect", "--plan", "--no-progress", exception: true)
    system(command, "collect", "--plan", "--env-file", "absent.env")
    abort "Missing explicit environment file accepted" unless $?.exitstatus == 2
    load File.join(loaded.full_gem_path, "examples/offline.rb")
    %w[parse collect].each do |name|
      system(RbConfig.ruby, File.join(loaded.full_gem_path, "examples", "\#{name}.rb"), "--help", exception: true)
    end
    FileUtils.chmod_R("u+w", loaded.full_gem_path)
  RUBY
  system(env, ruby, "-e", check, chdir: home, exception: true)
  # 同版本号也可能对应不同构建，逐一核对实际安装的包及文件字节。
  [ artifact, *candidates.values ].each do |path|
    package = Gem::Package.new(path)
    installed = File.join(home, "gems", package.spec.full_name)
    cached = File.join(home, "cache", package.spec.file_name)
    abort "Installed package mismatch: #{package.spec.name}" unless Digest::SHA256.file(path) == Digest::SHA256.file(cached)
    Dir.mktmpdir("candidate-") do |source|
      package.extract_files(source)
      package.spec.files.each do |file|
        next if File.directory?(File.join(source, file))
        abort "Candidate file mismatch: #{file}" unless FileUtils.compare_file(File.join(source, file), File.join(installed, file))
      end
    end
  end
end
