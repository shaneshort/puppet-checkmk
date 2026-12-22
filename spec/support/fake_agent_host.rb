# frozen_string_literal: true

require 'puppet/provider/package'
require 'json'
require 'open3'
require 'tmpdir'

# A simulated Debian agent host plus Checkmk server, used to exercise the whole
# agent lifecycle (download -> install -> register) through real Puppet
# transactions of the module's own manifest.
#
# The installed agent version is state owned by this object and can ONLY be
# changed by an install action (the package provider or the `apt-get install`
# exec), never directly by a test, so a spec cannot "pretend" an upgrade
# happened that the module did not perform.
class FakeAgentHost
  DEB_PATH = '/tmp/check-mk-agent.deb'

  class << self
    attr_accessor :current
  end

  # Version the Checkmk server currently offers (a test input: "the server was upgraded").
  attr_accessor :server_version
  # Make the apt-get install exec fail (simulates a broken/interrupted install).
  attr_accessor :fail_install
  # The CA the server signs agent certificates with and expects them from (a test input: Checkmk 2.5 moved from
  # "Site '<site>' local CA" to "Site '<site>' agent signing CA").
  attr_accessor :server_ca
  # Whether the agent can reach the server's agent receiver (a test input: an outage).
  attr_accessor :server_reachable
  # The issuer of the agent's client certificate, nil when not registered. Only `cmk-agent-ctl register` sets it.
  attr_reader :cert_issuer
  attr_reader :package_version, :hosts, :commands, :downloads, :installs, :registrations

  SITE_ID = 'cmk.example.com/mysite'
  OLD_CA = "Site 'mysite' local CA"
  NEW_CA = "Site 'mysite' agent signing CA"

  def initialize(server_version:, server_ca: NEW_CA)
    @server_version = server_version
    @server_ca = server_ca
    @server_reachable = true
    @package_version = nil
    @cert_issuer = nil
    @registrations = 0
    @fail_install = false
    @hosts = []
    @commands = []
    @downloads = 0
    @installs = 0
  end

  def installed?
    !@package_version.nil?
  end

  def registered
    !@cert_issuer.nil?
  end

  # What `cmk-agent-ctl status --json` prints for the current state: one compact line, like the real agent
  # (serde_json::to_string). The field layout matches a real 2.5.0p24 agent.
  def status_json
    connections = []
    if registered
      connections << {
        'site_id' => SITE_ID,
        'receiver_port' => 8000,
        'uuid' => '00000000-0000-0000-0000-000000000000',
        'local' => { 'connection_mode' => 'pull-agent', 'cert_info' => { 'issuer' => @cert_issuer, 'from' => 'x', 'to' => 'y' } },
        'remote' => remote_status,
      }
    end
    JSON.generate('version' => agent_ctl_version, 'agent_socket_operational' => true, 'ip_allowlist' => [], 'allow_legacy_pull' => false,
                  'connections' => connections)
  end

  def remote_status
    return { 'error' => 'error sending request for url (https://cmk.example.com:8000/mysite/agent-receiver/registration_status_v2/x)' } unless @server_reachable
    if @cert_issuer != @server_ca
      return { 'error' => %(Request failed with code 400 Bad Request: Client certificate was not issued by the expected CA (issuer: "#{@cert_issuer}", expected: "#{@server_ca}")) }
    end

    { 'hostname' => 'web-01.example.com', 'status' => nil, 'connection_mode' => 'pull-agent', 'message' => nil, 'type' => 'discoverable' }
  end

  # `cmk-agent-ctl --version` reports the upstream version without the package revision.
  def agent_ctl_version
    @package_version&.sub(%r{-\d+\z}, '')
  end

  def download_body
    @downloads += 1
    "DEB:#{@server_version}"
  end

  def disposition
    %(attachment; filename="check-mk-agent_#{@server_version}_all.deb")
  end

  def deb_version(path)
    File.read(path)[%r{\ADEB:(.+)\z}, 1]
  end

  # The only way the installed version changes.
  def install_from(path)
    version = deb_version(path)
    raise "#{path} is not a downloaded agent package" if version.nil?

    @installs += 1
    @package_version = version
  end

  # Handles every command the module runs, dispatched by Puppet::Util::Execution.execute.
  def execute(command, options = {})
    text = shell_text(command)
    @commands << text
    result = run(text)
    # like the real thing: failonfail raises on a non-zero exit status
    raise Puppet::ExecutionFailure, "Execution of '#{text}' returned #{result.exitstatus}: #{result}" if options[:failonfail] && result.exitstatus != 0

    result
  end

  def run(text)
    case text
    when %r{cmk-agent-ctl --version}
      return output('', 1) unless installed?

      output("cmk-agent-ctl #{agent_ctl_version}\n", 0)
    when %r{apt-get install .*#{Regexp.escape(DEB_PATH)}}
      return output('E: install failed', 100) if @fail_install

      install_from(DEB_PATH)
      output('', 0)
    when %r{dpkg-deb -f #{Regexp.escape(DEB_PATH)} Version}
      # the `unless` guard: exit 0 (=> skip) when the downloaded package is already installed
      output('', (deb_version(DEB_PATH) == @package_version) ? 0 : 1)
    when %r{cmk-agent-ctl status}
      # the register onlyif: run the manifest's real guard in /bin/sh against this host's status output
      run_guard(text)
    when %r{cmk-agent-ctl register}
      # like the real agent: fails when the server is unreachable, otherwise replaces this site's connection
      return output('error sending request', 1) unless @server_reachable

      @registrations += 1
      @cert_issuer = @server_ca
      output('', 0)
    else
      raise "FakeAgentHost: unexpected command #{text.inspect}"
    end
  end

  # `/bin/sh -c <script>` (the shell exec provider) -> the script; any other argv -> its words.
  def shell_text(command)
    return command.to_s unless command.is_a?(Array)

    (command[0, 2] == ['/bin/sh', '-c']) ? command[2].to_s : command.join(' ')
  end

  # Runs a shell script that calls `cmk-agent-ctl status --json`, with a stub that prints #status_json.
  def run_guard(script)
    Dir.mktmpdir('checkmk-fake-ctl') do |bin|
      json = File.join(bin, 'status.json')
      File.write(json, "#{status_json}\n")
      stub = File.join(bin, 'cmk-agent-ctl')
      File.write(stub, %(#!/bin/sh\n[ "$*" = "status --json" ] || exit 2\ncat '#{json}'\n))
      File.chmod(0o755, stub)
      out, status = Open3.capture2e({ 'PATH' => "#{bin}:/usr/bin:/bin" }, '/bin/sh', '-c', script)
      output(out, status.exitstatus)
    end
  end

  def output(text, status)
    Puppet::Util::Execution::ProcessOutput.new(text, status)
  end
end

# Stands in for the apt package provider: installs from `source` into the fake host.
Puppet::Type.type(:package).provide(:checkmk_fake, parent: Puppet::Provider::Package) do
  desc 'Fake provider used by the checkmk lifecycle spec'

  def self.instances
    []
  end

  def query
    version = FakeAgentHost.current.package_version
    version ? { name: @resource[:name], ensure: version, provider: :checkmk_fake } : nil
  end

  def install
    FakeAgentHost.current.install_from(@resource[:source])
  end

  def uninstall
    raise 'not supported by the fake provider'
  end
end
