#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "json"
require_relative "../exfil"
require_relative "../predicates"
require_relative "../visibility"
require_relative "../classify/registry"
require_relative "../classify/shell"
require_relative "../classify/commands/support"
require_relative "../classify/tool"
require_relative "sinks/walker"
require_relative "../path_forms"

module Polispec
  module Exfil
    module Sinks
      Part = Struct.new(:type, :value, keyword_init: true)
      Send = Struct.new(:route, :destination, :hosts, :parts, :inspectable, :trusted, :quiet, :gate, :complete, keyword_init: true)
      Write = Struct.new(:target, :parts, :sources, :mode_from, keyword_init: true)
      Analysis = Struct.new(:sends, :writes, :reads, keyword_init: true)

      SCRIPT_LIMIT = 1_048_576
      MAX_DEPTH = 1
      MAX_GLOB = 100
      MAX_STRINGS = 4000
      QUIET_URL = 256
      QUIET_ARGS = 256

      ENV_DUMP = /(?:\A|[\n;|&({]|\$\(|`)[ \t]*(?:env|printenv|set|export[ \t]+-p|declare[ \t]+-[px])[ \t]*(?=[|;&>)`\n]|\z)/.freeze
      NETWORK_CODE = Regexp.union(
        /\bimport[ \t]+(?:[\w.]+[ \t]*,[ \t]*)*(?:requests|httpx|aiohttp|smtplib|ftplib|paramiko|boto3|socket|websockets?|http\.client|urllib(?:\.request|3)?)\b/,
        /\bfrom[ \t]+(?:requests|httpx|aiohttp|smtplib|ftplib|paramiko|boto3|socket|websockets?|http\.client|http|urllib(?:\.request|3)?)[ \t]+import\b/,
        /__import__\(\s*['"](?:requests|httpx|socket|urllib)\b/,
        /\brequests\.(?:get|post|put|patch|delete|head|request|Session)\b/,
        /\burllib\.request\b|\burlopen\s*\(/,
        /\bNet::(?:HTTP|SMTP|FTP)|\bURI\.open\b|\b(?:Faraday|HTTParty|RestClient|Excon)\b|\b(?:TCPSocket|UDPSocket)\b|\bSocket\.tcp\b/,
        /\brequire[ \t]*\(?[ \t]*['"](?:net\/(?:http|smtp|ftp)|open-uri|socket|(?:node:)?(?:https?|net|dgram|tls))['"]/,
        /\bfrom[ \t]+['"](?:node:)?(?:https?|net|dgram|tls|axios)['"]|\bfetch\s*\(|\baxios\b|\bXMLHttpRequest\b|\bnew[ \t]+WebSocket\b/,
        /\bLWP::|\bIO::Socket\b|\bHTTP::(?:Tiny|Request)\b|\bcurl_(?:init|exec)\b|\bfsockopen\b|file_get_contents\s*\(\s*['"]https?:/,
        /\bInvoke-(?:WebRequest|RestMethod)\b|\b(?:iwr|irm)[ \t]+|System\.Net|\bNet\.WebClient\b/i,
        /(?:\bsystem\b|subprocess|popen|\bexec\w*\(|\bspawn\w*\()[^\n]{0,200}\b(?:curl|wget|scp|rsync|ncat|netcat)\b/
      )
      RUNTIME_DATA = /environ|\bENV\b|process\.env|getenv|\bopen\s*\(|\bread\w*\b|\bsys\.stdin\b|\$_|Get-Content/.freeze
      CODE_PATH = /'([^'\n]{1,512})'|"([^"\n]{1,512})"/.freeze
      URL_IN_TEXT = %r{(?:https?|ftp|wss?)://([^/'"`\s\\)<>]+)}i.freeze

      NETWORK_PROGRAMS = %w[curl wget http https xh aria2c nc ncat netcat socat telnet openssl-client ssh].freeze
      PASSERS = %w[cat head tail tac nl base64 base32 xxd od hexdump gzip gunzip bzip2 xz zstd zcat rev sort uniq cut grep egrep fgrep rg sed awk gawk jq yq tr paste column tee wc strings openssl gpg tar zip].freeze
      INTERPRETERS = { "python" => %w[-c], "node" => %w[-e --eval -p --print], "nodejs" => %w[-e --eval -p --print], "bun" => %w[-e --eval], "deno" => %w[eval],
                       "ruby" => %w[-e], "perl" => %w[-e -E], "php" => %w[-r], "powershell" => %w[-c -command -Command], "pwsh" => %w[-c -command -Command] }.freeze
      SHELL_RUNNERS = %w[bash sh zsh dash ksh ash].freeze
      CLOUD = %w[aws gcloud gsutil az doctl b2 s3cmd mc wrangler vercel netlify fly flyctl heroku supabase firebase].freeze
      CLOUD_READ = /\A(?:ls|list|describe|get|show|whoami|status|logs|version|help|info|tail|head)(?:-|\z)/.freeze
      CLOUD_BUILD = %w[deploy up publish push].freeze
      FORGE_READ = %w[view list status diff checks watch browse download clone checkout search].freeze
      DNS_TYPES = %w[a aaaa txt mx ns cname any soa ptr srv caa in].freeze
      BROWSERS = %w[xdg-open open gio sensible-browser firefox chromium chromium-browser google-chrome google-chrome-stable brave brave-browser].freeze
      INSTALLERS = %w[npm pnpm yarn gem cargo twine uv docker podman pip pip3 apt apt-get brew].freeze

      CURL_VALUE_LONG = %w[
        --output --data --data-raw --data-binary --data-ascii --data-urlencode --json --header --request --user --user-agent --referer --cookie --cookie-jar
        --form --form-string --upload-file --config --proxy --proxy-user --max-time --write-out --range --continue-at --cert --key --cacert --capath
        --connect-timeout --retry --retry-delay --retry-max-time --limit-rate --resolve --connect-to --interface --dns-servers --url --oauth2-bearer
        --aws-sigv4 --unix-socket --abstract-unix-socket --trace --trace-ascii --stderr --dump-header --netrc-file --pass --ciphers --max-filesize
        --speed-limit --speed-time --local-port --output-dir --variable --url-query --max-redirs --noproxy
      ].freeze
      CURL_VALUE_SHORT = "AbcCdDeEFhHKmoPQrTtuUwxXyYz"
      CURL_DATA = %w[-d --data --data-ascii --data-binary --data-urlencode --json --data-raw --url-query].freeze
      CONFIG_BYTES = 65_536
      CONFIG_FILE = /\A\s*(?:-{0,2}(?:data|data-binary|data-urlencode|json|form)|-[dF])\s*(?:[=:]\s*|\s+)"?[^"@\n]*@([^";\s]+)/.freeze
      CONFIG_UPLOAD = /\A\s*(?:-{0,2}upload-file|-T)\s*(?:[=:]\s*|\s+)"?([^"\s]+)/.freeze

      SYNC_ANYWHERE = %w[dropbox onedrive nextcloud syncthing pclouddrive cloudstorage googledrive].freeze
      SYNC_NAMES = ["google drive", "icloud drive", "mobile documents", "box sync"].freeze
      SYNC_HOME = %w[box sync mega megasync pcloud].freeze
      WEB_ROOTS = ["/var/www/", "/srv/www/", "/srv/http/", "/usr/share/nginx/", "/Library/WebServer/"].freeze
      PUBLIC_DIRS = %w[public public_html static htdocs wwwroot www].freeze
      TEMP_ROOTS = ["/tmp/", "/var/tmp/", "/dev/shm/", "/private/tmp/"].freeze
      MOUNTED = /\A(?:fuse\.(?!lxcfs|portal|snapfuse)|nfs|cifs|smb|9p|afs|ceph|glusterfs|davfs|sshfs)/.freeze
      ASSIGNED_ROUTE = /(?<![A-Za-z0-9_${])([A-Za-z0-9_]*_proxy|GH_HOST|GITLAB_HOST|GIT_SSH_COMMAND|GIT_SSH|RSYNC_RSH)=("[^"]*"|'[^']*'|[^\s;&|()<>"']*)/i.freeze
      CURL_THROUGH = %w[-x --proxy --proxy1.0 --preproxy --socks4 --socks4a --socks5 --socks5-hostname --doh-url].freeze
      SSH_ROUTE = /\A-[46AaCfGgKkMNnqsTtVvXxYyrBRO3p]*([JWFSo])(.*)\z/m.freeze
      CONTAINER_VALUE = %w[-e --env -v --volume --mount -p --publish -w --workdir -u --user --name --network --net --entrypoint --env-file -h --hostname --add-host --dns -l --label --platform --pull --restart -m --memory --cpus --device --security-opt --cap-add --cap-drop --ulimit --log-driver --log-opt --ipc --pid --userns --shm-size --tmpfs --group-add --gpus --runtime --expose --link --volumes-from --cidfile --ip -a --attach --uts --sysctl].freeze
      IMAGE_PROGRAMS = %w[curl wget httpie aria2c rclone].freeze
      CLUSTER_VALUE = %w[-n --namespace --context --kubeconfig -c --container --cluster --user -s --server --token --as --request-timeout -v --retries].freeze

      module_function

      def of(calls, cwd, trusted: Exfil.trusted)
        analyze(calls, cwd, trusted: trusted).sends
      end

      def analyze(calls, cwd, trusted: Exfil.trusted)
        Walker.new(cwd, trusted).run(calls)
      end

      def host_of(word)
        text = word.to_s
        if (match = %r{\A[a-z][a-z0-9+.\-]*://([^/?#]*)}i.match(text))
          authority = match[1].sub(/\A.*@/, "")
        elsif (match = %r{\A(?:[^@/\s]*@)?(\[[^\]]+\]|[^:/\s@?#]+)}.match(text))
          authority = match[1]
        else
          return nil
        end
        authority.start_with?("[") ? authority[/\A\[([^\]]*)\]/, 1] : authority.sub(/:[^:]*\z/, "")
      end

      def userinfo?(url)
        url.to_s.match?(%r{\A(?:[a-z][a-z0-9+.\-]*://)?[^/?#\s]*@}i)
      end

      def loopback?(host)
        text = host.to_s.downcase.sub(/\.\z/, "")
        text == "localhost" || text.end_with?(".localhost") || text.match?(/\A127(?:\.\d{1,3}){3}\z/) || %w[::1 0.0.0.0 ::].include?(text)
      end

      def trusted_host?(host, trusted)
        trusted.any? { |glob| !glob.start_with?("/", "~") && File.fnmatch?(glob, host.to_s, File::FNM_CASEFOLD) }
      end

      def trusted_path?(path, trusted)
        trusted.any? do |entry|
          next false unless entry.start_with?("/", "~")

          root = File.expand_path(entry).sub(%r{/+\z}, "")
          path == root || path.start_with?("#{root}/")
        end
      end

      def display_host(host)
        text = host.to_s
        return "an unknown host" if text.empty?
        return "an unresolved host" if text.match?(/[$`]/)

        labels = text.split(".").map do |label|
          label.length >= 20 || (label.length >= 12 && label.match?(/\d/) && label.match?(/[A-Za-z]/) && !label.include?("-")) ? "(long name)" : label
        end
        labels.last(3).join(".")[0, 80]
      end

      def real_path(path)
        expanded = File.expand_path(path.to_s)
        existing = expanded
        existing = File.dirname(existing) until File.exist?(existing) || existing == "/"
        joined = File.join(File.realpath(existing), expanded[existing.length..-1].to_s).sub(%r{/+\z}, "")
        joined.empty? ? "/" : joined
      rescue SystemCallError, ArgumentError
        File.expand_path(path.to_s)
      end

      def exposure(write, trusted)
        real = real_path(write.target)
        return nil if trusted_path?(real, trusted)

        lower = real.downcase
        return "a synced folder" if synced?(lower)
        return "a network or FUSE mount" if mounted?(real)
        return "removable media" if real.start_with?("/media/", "/run/media/", "/Volumes/")
        return "a web root" if below_any?(real, WEB_ROOTS)
        return "a world-readable temporary file" if below_any?(real, TEMP_ROOTS) && world_readable?(real, write.mode_from)

        repository_exposure(real)
      end

      def below_any?(real, roots)
        roots.any? { |root| PathForms.of(root).any? { |form| real.start_with?("#{form}/") } }
      end

      def synced?(lower)
        segments = lower.split("/")[0...-1]
        return true if segments.any? { |part| SYNC_ANYWHERE.include?(part) || SYNC_NAMES.include?(part) || part.start_with?("dropbox (", "onedrive -") }

        home = "#{Dir.home.downcase}/"
        lower.start_with?(home) && SYNC_HOME.include?(lower.delete_prefix(home).split("/").first.to_s)
      end

      def mounted?(path)
        return false unless File.directory?("/proc/self")

        points = HookMemo.fetch(:exfil_mounts) do
          File.foreach("/proc/self/mounts").map do |line|
            _, point, type = line.split(" ", 4)
            point.gsub("\\040", " ") if point && point != "/" && MOUNTED.match?(type.to_s)
          end.compact
        end
        points.any? { |point| path.start_with?("#{point}/") }
      rescue SystemCallError
        true
      end

      def world_readable?(path, mode_from)
        mode = if File.exist?(path)
                 File.stat(path).mode
               else
                 source = mode_from && File.file?(mode_from) ? File.stat(mode_from).mode : 0o666
                 source & ~0o022
               end
        return false if (mode & 0o004).zero?

        parent = File.dirname(path)
        until parent == "/"
          return false if File.directory?(parent) && (File.stat(parent).mode & 0o001).zero?

          parent = File.dirname(parent)
        end
        true
      rescue SystemCallError
        true
      end

      def repository_exposure(real)
        top = Predicates.toplevel(real)
        return nil unless top

        relative = real.delete_prefix("#{top}/")
        return nil if relative.start_with?(".git/")
        return "a public or static directory of a project" if relative.split("/")[0...-1].any? { |part| PUBLIC_DIRS.include?(part.downcase) }

        url = Visibility.remote_url(top, "origin")
        return nil unless url && Visibility.public?(url)

        _, status = Predicates.git(top, "check-ignore", "-q", "--", relative)
        status.success? ? nil : "a file in a public repository"
      end
    end
  end
end
