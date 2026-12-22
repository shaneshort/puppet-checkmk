# @summary Installs CheckMK Agent
class checkmk::install::agent {
  case $facts['os']['family'] {
    'Debian': {
      agent_package { '/tmp/check-mk-agent.deb':
        ensure       => $checkmk::agent_package_ensure,
        url          => "${checkmk::agent_download_protocol}://${checkmk::agent_download_host}",
        bearer_token => $checkmk::automation_user_password,
        site_name    => $checkmk::site_name,
        os_type      => 'linux_deb',
      }

      package { 'check-mk-agent':
        ensure   => installed,
        provider => 'apt',
        source   => '/tmp/check-mk-agent.deb',
        require  => Agent_package['/tmp/check-mk-agent.deb'],
      }

      # `package { ensure => installed }` never upgrades an installed package, so when agent_package
      # downloads a package for a different agent version (an upgrade, or a downgrade to the server's
      # version) it has to be installed explicitly. refreshonly + the `unless` guard means this does
      # nothing on a first install (the package resource has just installed that same version) and
      # nothing on a run where no package was downloaded.
      exec { 'upgrade checkmk agent':
        command     => 'apt-get install -y --allow-downgrades /tmp/check-mk-agent.deb',
        provider    => 'shell',
        path        => ['/usr/local/sbin', '/usr/local/bin', '/usr/sbin', '/usr/bin', '/sbin', '/bin'],
        environment => ['DEBIAN_FRONTEND=noninteractive'],
        # lint:ignore:single_quote_string_with_variables (the ${Version} is a dpkg-query format for the shell, not a Puppet variable)
        unless      => 'test "$(dpkg-deb -f /tmp/check-mk-agent.deb Version)" = "$(dpkg-query -W -f=\'${Version}\' check-mk-agent)"',
        # lint:endignore
        refreshonly => true,
        subscribe   => Agent_package['/tmp/check-mk-agent.deb'],
        require     => Package['check-mk-agent'],
      }

      create_host { $checkmk::hostname:
        ensure       => present,
        url          => "${checkmk::agent_download_protocol}://${checkmk::agent_download_host}",
        bearer_token => $checkmk::automation_user_password,
        site_name    => $checkmk::site_name,
        folder       => $checkmk::agent_folder,
        require      => Package['check-mk-agent'],
      }
      Package['check-mk-agent'] -> Create_host[$facts['fqdn']]

      $registration_server = checkmk::registration_server(
        "${checkmk::agent_download_protocol}://${checkmk::agent_download_host}",
        $checkmk::site_name,
      )

      # Register when the agent has no connections, or when the server rejects this site's connection because its
      # client certificate came from another CA (agents registered before Checkmk 2.5 hold a certificate from
      # "Site '<site>' local CA"; 2.5 expects "Site '<site>' agent signing CA"). Any other remote error, such as the
      # server being unreachable, must not re-register, or every run during an outage would try again.
      #
      # `status --json` prints one compact line (joined into one anyway, in case it is ever pretty-printed); grep -o
      # pulls out, in order, an empty connection list, each connection's site_id and the wrong-CA error. Joined on
      # one line again, the error belongs to this site's connection when it directly follows this site's site_id. This works on compact and pretty-printed JSON and
      # needs only grep and tr. `register` replaces an existing connection to the same site (the registry keeps
      # one connection per site id), so no delete is needed first.
      $no_connections = '"connections":[[:space:]]*\[[[:space:]]*\]'
      $any_site_id = '"site_id":[[:space:]]*"[^"]*"'
      $wrong_ca = 'Client certificate was not issued by the expected CA'

      exec { 'register checkmk agent':
        command  => "/usr/bin/cmk-agent-ctl register --hostname ${checkmk::hostname} --server ${registration_server} --site ${checkmk::site_name} --user automation --password ${checkmk::automation_user_password} --trust-cert",
        provider => 'shell',
        path     => ['/usr/local/sbin', '/usr/local/bin', '/usr/sbin', '/usr/bin', '/sbin', '/bin'],
        require  => [Package['check-mk-agent'], Exec['upgrade checkmk agent'], Create_host[$facts['fqdn']]],
        onlyif   => "cmk-agent-ctl status --json | tr '\\n' ' ' | grep -oE '${no_connections}|${any_site_id}|${wrong_ca}' | tr '\\n' ' ' | grep -qE '${no_connections}|/${checkmk::site_name}\" ${wrong_ca}'",
      }
    }
    default: {
      fail('Unsupported OS family')
    }
  }
}
