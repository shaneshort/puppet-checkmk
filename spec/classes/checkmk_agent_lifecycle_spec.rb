# frozen_string_literal: true

require 'spec_helper'
require 'English'
require_relative '../support/transaction_helpers'
require_relative '../support/fake_agent_host'

# Applies the module's real `checkmk::install::agent` manifest as Puppet
# transactions against a simulated host and Checkmk server. Only HTTP
# (WebMock), the command line and the apt package provider are faked, and the
# installed agent version can only change through an install action performed
# by the module itself (see FakeAgentHost).
describe 'checkmk', type: :class, transaction: true do
  let(:hostname) { 'web-01.example.com' }
  let(:facts) { { 'os' => { 'family' => 'Debian' }, 'fqdn' => hostname } }
  let(:params) do
    {
      'mode' => 'agent',
      'automation_user_password' => 's3cret',
      'agent_download_host' => 'cmk.example.com',
      'site_name' => 'mysite',
      'hostname' => hostname,
      'agent_folder' => '/linux',
    }
  end
  let(:host) { FakeAgentHost.new(server_version: '2.2.0p10-1') }
  let(:api) { 'http://cmk.example.com/mysite/check_mk/api/1.0' }
  let(:agent_ref) { "Agent_package[#{FakeAgentHost::DEB_PATH}]" }
  let(:package_ref) { 'Package[check-mk-agent]' }
  let(:host_ref) { "Create_host[#{hostname}]" }
  let(:register_ref) { 'Exec[register checkmk agent]' }
  let(:upgrade_ref) { 'Exec[upgrade checkmk agent]' }

  let(:catalog) do
    cat = catalogue
    cat.resource('Package', 'check-mk-agent')[:provider] = 'checkmk_fake'
    cat.resources.select { |resource| resource.type == 'Exec' }.each { |resource| resource[:provider] = 'shell' }
    cat
  end

  def apply(noop: false)
    apply_catalogue(catalog, noop: noop)
  end

  before do
    # The manifest hard-codes this path. Never touch a file we did not create.
    skip "refusing to use #{FakeAgentHost::DEB_PATH}: it already exists" if File.exist?(FakeAgentHost::DEB_PATH)
    @owns_deb = true

    isolate_puppet_state(Dir.mktmpdir('checkmk-lifecycle'))
    FakeAgentHost.current = host
    allow(Puppet::Util::Execution).to receive(:execute) { |command, options| host.execute(command, options) }

    stub_request(:get, "#{api}/domain-types/internal/actions/discover-receiver/invoke").to_return(status: 200, body: '8000')
    stub_request(:head, %r{#{api}/domain-types/agent/actions/download/invoke}).to_return { { status: 200, headers: { 'Content-Disposition' => host.disposition } } }
    stub_request(:get, %r{#{api}/domain-types/agent/actions/download/invoke}).to_return { { status: 200, body: host.download_body } }
    stub_request(:get, %r{#{api}/objects/host_config/}).to_return { |request| { status: host.hosts.include?(request.uri.path.split('/').last) ? 200 : 404, body: '{}' } }
    stub_request(:post, "#{api}/domain-types/host_config/collections/all").to_return do |request|
      host.hosts << JSON.parse(request.body)['host_name']
      { status: 200, body: '{}' }
    end
  end

  after do
    FakeAgentHost.current = nil
    File.delete(FakeAgentHost::DEB_PATH) if @owns_deb && File.exist?(FakeAgentHost::DEB_PATH)
  end

  context 'agent lifecycle on a fresh node' do
    it 'downloads, installs and registers the agent, then stays quiet on repeat applies and noops' do
      first = apply

      expect(touched(first)).to include(agent_ref, package_ref, host_ref, register_ref)
      expect(host.package_version).to eq('2.2.0p10-1')
      expect(host.registered).to be(true)
      expect(host.downloads).to eq(1)

      2.times { expect(touched(apply)).to be_empty }
      expect(touched(apply(noop: true))).to be_empty
      expect(host.downloads).to eq(1)
      expect(host.installs).to eq(1)
    end

    it 'does not reinstall the package it has just installed' do
      apply

      expect(host.commands.grep(%r{apt-get install})).to be_empty
    end
  end

  context 'agent lifecycle when the server later offers a different agent version' do
    before do
      apply
      host.server_version = '2.2.0p12-1'
    end

    it 'reports the pending upgrade in noop without downloading or installing' do
      report = apply(noop: true)

      expect(touched(report)).to include(agent_ref)
      expect(host.package_version).to eq('2.2.0p10-1')
      expect(host.downloads).to eq(1)
    end

    it 'upgrades the installed agent, then converges: a second apply and noop are quiet' do
      upgrade = apply

      expect(touched(upgrade)).to include(agent_ref, upgrade_ref)
      expect(host.package_version).to eq('2.2.0p12-1')
      expect(host.agent_ctl_version).to eq('2.2.0p12')
      expect(host.downloads).to eq(2)
      expect(host.commands.grep(%r{cmk-agent-ctl register}).size).to eq(1)

      2.times { expect(touched(apply)).to be_empty }
      expect(touched(apply(noop: true))).to be_empty
      expect(host.downloads).to eq(2)
      expect(host.installs).to eq(2)
    end

    it 'converges when the server offers an older version (downgrade)' do
      host.server_version = '2.2.0p8-1'

      expect(touched(apply)).to include(agent_ref, upgrade_ref)
      expect(host.package_version).to eq('2.2.0p8-1')
      expect(touched(apply)).to be_empty
    end

    it 'fails and retries on the next run when the install fails, without registering again' do
      host.fail_install = true
      failed = apply

      expect(status_of(failed, upgrade_ref).failed).to be(true)
      expect(status_of(failed, register_ref).skipped).to be(true)
      expect(host.package_version).to eq('2.2.0p10-1')

      host.fail_install = false
      expect(touched(apply)).to include(agent_ref, upgrade_ref)
      expect(host.package_version).to eq('2.2.0p12-1')
      expect(touched(apply)).to be_empty
    end
  end

  context 'agent lifecycle upgrade guard' do
    # Runs the manifest's real `unless` string in /bin/sh, with dpkg stubs that insist on the exact arguments,
    # so quoting mistakes in the manifest cannot hide behind the fake host.
    def guard_exit_status(deb_version:, installed_version:)
      guard = catalogue.resource('Exec', 'upgrade checkmk agent')[:unless]
      Dir.mktmpdir('checkmk-guard') do |bin|
        write_stub(bin, 'dpkg-deb', '[ "$1 $2 $3" = "-f /tmp/check-mk-agent.deb Version" ] || exit 2; echo "$DEB_VERSION"')
        write_stub(bin, 'dpkg-query', %q([ "$1 $2 $3" = '-W -f=${Version} check-mk-agent' ] || exit 2; printf "%s" "$INSTALLED_VERSION"))
        env = { 'PATH' => "#{bin}:/usr/bin:/bin", 'DEB_VERSION' => deb_version, 'INSTALLED_VERSION' => installed_version }
        system(env, '/bin/sh', '-c', guard)
        $CHILD_STATUS.exitstatus
      end
    end

    def write_stub(dir, name, body)
      path = File.join(dir, name)
      File.write(path, "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, path)
    end

    it 'exits 0 (skip the install) when the downloaded package is already installed' do
      expect(guard_exit_status(deb_version: '2.2.0p12-1', installed_version: '2.2.0p12-1')).to eq(0)
    end

    it 'exits 1 (run the install) when the downloaded package differs from the installed one' do
      expect(guard_exit_status(deb_version: '2.2.0p12-1', installed_version: '2.2.0p10-1')).to eq(1)
    end
  end

  context 'agent lifecycle when the agent holds a certificate from the old site CA' do
    # Registered under Checkmk 2.1, then the server was upgraded to 2.5, which expects certificates from the
    # agent signing CA and rejects the old one in the agent's remote status.
    let(:host) { FakeAgentHost.new(server_version: '2.2.0p10-1', server_ca: FakeAgentHost::OLD_CA) }

    before do
      apply
      host.server_ca = FakeAgentHost::NEW_CA
    end

    it 'reports the pending registration in noop without registering' do
      expect(touched(apply(noop: true))).to include(register_ref)
      expect(host.registrations).to eq(1)
      expect(host.cert_issuer).to eq(FakeAgentHost::OLD_CA)
    end

    it 're-registers once, then stays quiet on repeat applies and noops' do
      expect(touched(apply)).to include(register_ref)
      expect(host.registrations).to eq(2)
      expect(host.cert_issuer).to eq(FakeAgentHost::NEW_CA)

      2.times { expect(touched(apply)).to be_empty }
      expect(touched(apply(noop: true))).to be_empty
      expect(host.registrations).to eq(2)
    end

    it 'does not try to re-register while the server is unreachable, and does once it is back' do
      host.server_reachable = false
      2.times { expect(touched(apply)).not_to include(register_ref) }
      expect(host.registrations).to eq(1)

      host.server_reachable = true
      expect(touched(apply)).to include(register_ref)
      expect(host.registrations).to eq(2)
      expect(touched(apply)).to be_empty
    end
  end

  context 'agent lifecycle with a registered agent' do
    before { apply }

    it 'does not re-register a healthy connection' do
      2.times { expect(touched(apply)).to be_empty }
      expect(host.registrations).to eq(1)
      expect(host.commands.grep(%r{cmk-agent-ctl register}).size).to eq(1)
    end

    it 'does not re-register while the server is unreachable' do
      host.server_reachable = false

      2.times { expect(touched(apply)).not_to include(register_ref) }
      expect(touched(apply(noop: true))).to be_empty
      expect(host.registrations).to eq(1)
      expect(host.commands.grep(%r{cmk-agent-ctl register}).size).to eq(1)
    end
  end

  context 'agent lifecycle register guard' do
    # Runs the manifest's real `onlyif` string in /bin/sh, with a cmk-agent-ctl stub that insists on the exact
    # arguments, so quoting mistakes in the manifest cannot hide behind the fake host.
    let(:params) { super().merge('site_name' => 'default') }

    # Real `cmk-agent-ctl status --json` output of a 2.5.0p24 agent registered under Checkmk 2.1 (host name and
    # UUID replaced). The real agent prints compact JSON on one line.
    let(:old_ca_status) do
      '{"version":"2.5.0p24","agent_socket_operational":true,"ip_allowlist":[],"allow_legacy_pull":false,' \
        '"connections":[{"site_id":"cmk.example.com/default","receiver_port":8000,"uuid":"00000000-0000-0000-0000-000000000000",' \
        '"local":{"connection_mode":"pull-agent","cert_info":{"issuer":"Site \'default\' local CA",' \
        '"from":"Fri, 27 Jan 2023 03:33:59 +0000","to":"Wed, 30 May 3021 03:33:59 +0000"}},' \
        '"remote":{"error":"Request failed with code 400 Bad Request: Client certificate was not issued by the expected CA ' \
        '(issuer: \\"Site \'default\' local CA\\", expected: \\"Site \'default\' agent signing CA\\")"}}]}'
    end
    let(:healthy_status) do
      old_ca_status.sub(%r{"remote":\{.*\}\}\]\}\z}, '"remote":{"hostname":"web-01.example.com","status":null,"connection_mode":"pull-agent","message":null,"type":"discoverable"}}]}')
                   .sub("Site 'default' local CA", "Site 'default' agent signing CA")
    end
    let(:unreachable_status) do
      old_ca_status.sub(%r{"remote":\{.*\}\}\]\}\z},
                        '"remote":{"error":"error sending request for url (https://cmk.example.com:8000/default/agent-receiver/registration_status_v2/00000000-0000-0000-0000-000000000000): ' \
                        'error trying to connect: tcp connect error: Connection refused (os error 111)"}}]}')
    end
    let(:no_connections_status) { '{"version":"2.5.0p24","agent_socket_operational":true,"ip_allowlist":[],"allow_legacy_pull":false,"connections":[]}' }

    before do
      stub_request(:get, 'http://cmk.example.com/default/check_mk/api/1.0/domain-types/internal/actions/discover-receiver/invoke').to_return(status: 200, body: '8000')
    end

    def guard_exit_status(status_output)
      guard = catalogue.resource('Exec', 'register checkmk agent')[:onlyif]
      Dir.mktmpdir('checkmk-guard') do |bin|
        File.write(File.join(bin, 'status.json'), "#{status_output}\n")
        write_stub(bin, 'cmk-agent-ctl', %([ "$*" = "status --json" ] || exit 2; cat '#{bin}/status.json'))
        system({ 'PATH' => "#{bin}:/usr/bin:/bin" }, '/bin/sh', '-c', guard)
        $CHILD_STATUS.exitstatus
      end
    end

    def write_stub(dir, name, body)
      path = File.join(dir, name)
      File.write(path, "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, path)
    end

    def pretty(json)
      JSON.pretty_generate(JSON.parse(json))
    end

    it 'uses real JSON fixtures' do
      [old_ca_status, healthy_status, unreachable_status, no_connections_status].each { |json| expect { JSON.parse(json) }.not_to raise_error }
      expect(JSON.parse(healthy_status)['connections'][0]['remote']).not_to have_key('error')
      expect(JSON.parse(unreachable_status)['connections'][0]['remote']['error']).to start_with('error sending request')
    end

    it 'exits 0 (register) when the server rejects the certificate from the old site CA' do
      expect(guard_exit_status(old_ca_status)).to eq(0)
      expect(guard_exit_status(pretty(old_ca_status))).to eq(0)
    end

    it 'exits 0 (register) when there are no connections' do
      expect(guard_exit_status(no_connections_status)).to eq(0)
      expect(guard_exit_status(pretty(no_connections_status))).to eq(0)
    end

    it 'exits 1 (skip) when the connection is healthy' do
      expect(guard_exit_status(healthy_status)).to eq(1)
      expect(guard_exit_status(pretty(healthy_status))).to eq(1)
    end

    it 'exits 1 (skip) when the server is unreachable' do
      expect(guard_exit_status(unreachable_status)).to eq(1)
      expect(guard_exit_status(pretty(unreachable_status))).to eq(1)
    end

    it 'exits 1 (skip) when only a connection to another site has the wrong CA' do
      other_site = old_ca_status.sub('cmk.example.com/default', 'cmk.example.com/other')
      two_sites = healthy_status.sub(%r{\]\}\z}, ",#{JSON.parse(other_site)['connections'][0].to_json}]}")

      expect(guard_exit_status(other_site)).to eq(1)
      expect(guard_exit_status(two_sites)).to eq(1)
      expect(guard_exit_status(pretty(two_sites))).to eq(1)
    end

    it 'exits non-zero (skip) when cmk-agent-ctl prints nothing' do
      expect(guard_exit_status('')).not_to eq(0)
    end
  end
end
