#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

module Polispec
  module Exfil
    module Patterns
      Entry = Struct.new(:kind, :category, :severity, :confidence, :anchors, :fold, :numeric, :before, :after, :regex, :validator, :path, :digest, :generic, keyword_init: true)

      LIST = []

      def self.add(kind, category, regex, anchors: nil, fold: false, numeric: false, before: 96, after: 640, severity: "high", confidence: 0.95, validator: :token, path: nil, digest: true, generic: false)
        LIST << Entry.new(kind: kind, category: category, severity: severity, confidence: confidence, anchors: anchors, fold: fold, numeric: numeric,
                          before: before, after: after, regex: regex, validator: validator, path: path, digest: digest, generic: generic)
      end

      add "armored_private_key", "private_key",
          /-----BEGIN (?<label>[A-Z0-9 ]{3,40})-----(?<v>(?:(?!-----).){40,16000})/m,
          anchors: ["-----BEGIN "], before: 16, after: 16_200, validator: :armor
      add "putty_private_key", "private_key",
          /Private-Lines: ?\d{1,4}(?:\r?\n|\\n)(?<v>[A-Za-z0-9+\/=\r\n\\]{40,16000})/,
          anchors: ["Private-Lines"], before: 16, after: 16_200, validator: :pem
      add "age_secret_key", "private_key", /AGE-SECRET-KEY-1(?<s>[QPZRY9X8GF2TVDW0S3JN54KHCE6MUA7L]{58})/, anchors: ["AGE-SECRET-KEY-1"]

      add "aws_access_key_id", "credential", /(?<![A-Za-z0-9])(?:AKIA|ASIA)(?<s>[0-9A-Z]{16})(?![A-Za-z0-9])/, anchors: ["AKIA", "ASIA"]
      add "aws_secret_access_key", "credential",
          /(?:aws_?secret_?(?:access_?)?key|secret_?access_?key)["']?\s{0,4}(?:=>|[:=,])\s{0,4}["']?(?<v>[A-Za-z0-9\/+]{40})(?![A-Za-z0-9\/+=])/i,
          anchors: ["secret"], fold: true, validator: :secretish

      add "google_api_key", "credential", /(?<![A-Za-z0-9_\-])AIza(?<s>[0-9A-Za-z_\-]{35})(?![A-Za-z0-9_\-])/, anchors: ["AIza"]
      add "google_oauth_client_secret", "credential", /(?<![A-Za-z0-9_\-])GOCSPX-(?<s>[A-Za-z0-9_\-]{28})(?![A-Za-z0-9_\-])/, anchors: ["GOCSPX-"]
      add "google_oauth_access_token", "credential", /(?<![A-Za-z0-9_\-])ya29\.(?<s>[A-Za-z0-9_\-]{30,2048})/, anchors: ["ya29."], after: 2200
      add "google_oauth_refresh_token", "credential", /(?<![A-Za-z0-9_\-\/])1\/\/0(?<s>[A-Za-z0-9_\-]{40,256})/, anchors: ["1//0"], validator: :mixed_token

      add "azure_storage_key", "credential", /AccountKey=(?<v>[A-Za-z0-9+\/]{86}==)/, anchors: ["AccountKey="]
      add "azure_shared_access_key", "credential", /SharedAccessKey=(?<v>[A-Za-z0-9+\/]{43}=)/, anchors: ["SharedAccessKey="]
      add "azure_sas_signature", "credential", /sv=20\d\d-\d\d-\d\d[^\s"']{0,400}?[?&;]sig=(?<v>[A-Za-z0-9%]{40,128})/, anchors: ["sv=20"], after: 700
      add "database_connection_string", "credential",
          /(?:Server|Data Source)=[^;\n]{1,200};[^\n]{0,300}?(?:Password|Pwd)=(?<v>[^;"'\n]{6,128})/i,
          anchors: ["server=", "data source="], fold: true

      add "digitalocean_token", "credential", /(?<![A-Za-z0-9_])do[opr]_v1_(?<s>[a-f0-9]{64})(?![A-Za-z0-9])/, anchors: ["_v1_"]
      add "cloudflare_token", "credential",
          /(?:cloudflare[A-Za-z_\-]{0,24}(?:token|key)|\bCF_API_(?:TOKEN|KEY))["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[A-Za-z0-9_\-]{37,45})(?![A-Za-z0-9_\-])/i,
          anchors: ["cloudflare", "cf_api"], fold: true, validator: :secretish
      add "cloudflare_origin_ca_key", "credential", /(?<![A-Za-z0-9])v1\.0-(?<s>[a-f0-9]{24}-[a-f0-9]{146})/, anchors: ["v1.0-"]
      add "hetzner_token", "credential",
          /(?:hetzner[A-Za-z_\-]{0,24}(?:token|key)|\bHCLOUD_TOKEN)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[A-Za-z0-9]{64})(?![A-Za-z0-9])/i,
          anchors: ["hetzner", "hcloud"], fold: true, validator: :secretish
      add "heroku_token", "credential", /(?<![A-Za-z0-9_\-])HRKU-(?<s>[A-Za-z0-9_\-]{30,128})/, anchors: ["HRKU-"]
      add "heroku_api_key", "credential",
          /heroku[A-Za-z_\-]{0,16}(?:api_?key|token)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>\h{8}-\h{4}-\h{4}-\h{4}-\h{12})/i,
          anchors: ["heroku"], fold: true
      add "fly_token", "credential", /(?<![A-Za-z0-9_])(?:fm[12]r?|fo1)_(?<s>[A-Za-z0-9+\/=_\-]{40,4096})/, anchors: ["fm1", "fm2", "fo1_"], after: 4200, validator: :mixed_token
      add "vercel_token", "credential", /(?<![A-Za-z0-9_])vc[pkiar]_(?<s>[A-Za-z0-9]{40,80})(?![A-Za-z0-9_])/, anchors: ["vcp_", "vck_", "vci_", "vca_", "vcr_"], validator: :mixed_token
      add "vercel_token", "credential",
          /\bVERCEL_(?:API_)?TOKEN["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[A-Za-z0-9]{24})(?![A-Za-z0-9])/i,
          anchors: ["vercel_"], fold: true, validator: :secretish
      add "netlify_token", "credential", /(?<![A-Za-z0-9_])nfp_(?<s>[A-Za-z0-9]{36,64})(?![A-Za-z0-9_])/, anchors: ["nfp_"]
      add "netlify_token", "credential",
          /\bNETLIFY_(?:AUTH_)?TOKEN["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[A-Za-z0-9_\-]{40,64})(?![A-Za-z0-9_\-])/i,
          anchors: ["netlify_"], fold: true, validator: :secretish
      add "supabase_token", "credential", /(?<![A-Za-z0-9_])(?:sbp_(?<s>[a-f0-9]{40})|sb_secret_[A-Za-z0-9_\-]{24,64})(?![A-Za-z0-9])/, anchors: ["sbp_", "sb_secret_"]

      add "github_token", "credential", /(?<![A-Za-z0-9_])ghp_(?<s>[A-Za-z0-9]{36,255})(?![A-Za-z0-9_])/, anchors: ["ghp_"], after: 320
      add "github_oauth_token", "credential", /(?<![A-Za-z0-9_])gho_(?<s>[A-Za-z0-9]{36,255})(?![A-Za-z0-9_])/, anchors: ["gho_"], after: 320
      add "github_app_token", "credential", /(?<![A-Za-z0-9_])gh[us]_(?<s>[A-Za-z0-9]{36,255})(?![A-Za-z0-9_])/, anchors: ["ghu_", "ghs_"], after: 320
      add "github_refresh_token", "credential", /(?<![A-Za-z0-9_])ghr_(?<s>[A-Za-z0-9]{36,255})(?![A-Za-z0-9_])/, anchors: ["ghr_"], after: 320
      add "github_fine_grained_token", "credential", /(?<![A-Za-z0-9_])github_pat_(?<s>[A-Za-z0-9_]{60,255})(?![A-Za-z0-9_])/, anchors: ["github_pat_"], after: 320
      add "gitlab_token", "credential", /(?<![A-Za-z0-9_\-])gl(?:pat|dt|rt|ft|ptt|cbt|soat)-(?<s>[A-Za-z0-9_\-]{20,64})/, anchors: ["glpat-", "gldt-", "glrt-", "glft-", "glptt-", "glcbt-", "glsoat-"], validator: :mixed_token
      add "bitbucket_token", "credential", /(?<![A-Za-z0-9_])(?:ATBB|ATCTT3)(?<s>[A-Za-z0-9_\-=]{24,512})/, anchors: ["ATBB", "ATCTT3"], validator: :mixed_token
      add "atlassian_token", "credential", /(?<![A-Za-z0-9_])ATATT3(?<s>[A-Za-z0-9_\-=]{40,512})/, anchors: ["ATATT3"], validator: :mixed_token

      add "slack_token", "credential", /(?<![A-Za-z0-9_\-])xox[abeoprs]-(?<s>\d[A-Za-z0-9\-]{14,250})/, anchors: ["xox"]
      add "slack_app_token", "credential", /(?<![A-Za-z0-9_\-])xapp-\d-(?<s>[A-Z0-9]{8,16}-\d{8,16}-[a-f0-9]{32,80})/, anchors: ["xapp-"]
      add "slack_webhook", "credential", /hooks\.slack\.com\/services\/T[A-Z0-9]{6,14}\/B[A-Z0-9]{6,14}\/(?<v>[A-Za-z0-9]{20,48})/, anchors: ["hooks.slack.com"]
      add "discord_token", "credential", /(?<![A-Za-z0-9_\-.])(?<v>[MNO][A-Za-z\d]{23,27}\.[A-Za-z0-9_\-]{6}\.[A-Za-z0-9_\-]{27,40})(?![A-Za-z0-9_\-])/, anchors: ["discord", "bot"], fold: true, before: 200, after: 200, validator: :discord
      add "discord_webhook", "credential", /discord(?:app)?\.com\/api\/webhooks\/\d{17,20}\/(?<v>[A-Za-z0-9_\-]{60,90})/, anchors: ["/api/webhooks/"]
      add "telegram_bot_token", "credential", /(?<![A-Za-z0-9])\d{8,10}:AA(?<s>[A-Za-z0-9_\-]{33})(?![A-Za-z0-9_\-])/, anchors: [":AA"]
      add "twilio_api_key", "credential", /(?<![A-Za-z0-9])SK(?<s>[0-9a-f]{32})(?![A-Za-z0-9])/, anchors: ["SK"], before: 8, after: 48
      add "twilio_auth_token", "credential",
          /twilio[A-Za-z_\-]{0,24}(?:token|secret)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[0-9a-f]{32})(?![A-Za-z0-9])/i,
          anchors: ["twilio"], fold: true
      add "sendgrid_key", "credential", /(?<![A-Za-z0-9_])SG\.(?<s>[A-Za-z0-9_\-]{22}\.[A-Za-z0-9_\-]{43})(?![A-Za-z0-9_\-])/, anchors: ["SG."]
      add "mailgun_key", "credential", /mailgun[^\n]{0,80}?(?<![A-Za-z0-9\-])key-(?<s>[0-9a-f]{32})(?![A-Za-z0-9])/i, anchors: ["mailgun"], fold: true
      add "mailchimp_key", "credential", /(?<![A-Za-z0-9])(?<v>[0-9a-f]{32}-us\d{1,2})(?![A-Za-z0-9])/, anchors: ["-us"], before: 48, after: 8
      add "postmark_token", "credential",
          /(?:postmark[A-Za-z_\-]{0,24}(?:token|key)|X-Postmark-Server-Token)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>\h{8}-\h{4}-\h{4}-\h{4}-\h{12})/i,
          anchors: ["postmark"], fold: true

      add "stripe_secret_key", "credential", /(?<![A-Za-z0-9_])[sr]k_(?:live|test)_(?<s>[A-Za-z0-9]{20,247})(?![A-Za-z0-9_])/, anchors: ["k_live_", "k_test_"], after: 320
      add "stripe_webhook_secret", "credential", /(?<![A-Za-z0-9_])whsec_(?<s>[A-Za-z0-9]{32,128})(?![A-Za-z0-9_])/, anchors: ["whsec_"]
      add "square_token", "credential", /(?<![A-Za-z0-9_])sq0(?:atp|csp)-(?<s>[A-Za-z0-9_\-]{22,43})/, anchors: ["sq0atp-", "sq0csp-"]
      add "square_token", "credential",
          /square[A-Za-z_\-]{0,24}token["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>EAAA[A-Za-z0-9_\-]{60})/i,
          anchors: ["square"], fold: true
      add "paypal_token", "credential", /access_token\$production\$(?<s>[a-z0-9]{13,20}\$[a-f0-9]{32})/, anchors: ["access_token$production$"]
      add "paypal_client_secret", "credential",
          /paypal[A-Za-z_\-]{0,24}secret["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>E[A-Za-z0-9_\-]{50,90})(?![A-Za-z0-9_\-])/i,
          anchors: ["paypal"], fold: true, validator: :secretish
      add "shopify_token", "credential", /(?<![A-Za-z0-9_])shp(?:at|ca|pa|ss)_(?<s>[a-fA-F0-9]{32})(?![A-Za-z0-9])/, anchors: ["shpat_", "shpca_", "shppa_", "shpss_"]
      add "plaid_token", "credential", /(?<![A-Za-z0-9_])access-(?:sandbox|development|production)-(?<s>\h{8}-\h{4}-\h{4}-\h{4}-\h{12})/, anchors: ["access-sandbox-", "access-development-", "access-production-"]
      add "plaid_secret", "credential",
          /plaid[A-Za-z_\-]{0,24}secret["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[a-f0-9]{30})(?![A-Za-z0-9])/i,
          anchors: ["plaid"], fold: true

      add "openai_key", "credential", /(?<![A-Za-z0-9_\-])sk-(?:proj|svcacct|admin)-(?<s>[A-Za-z0-9_\-]{40,256})/, anchors: ["sk-proj-", "sk-svcacct-", "sk-admin-"], after: 320, validator: :mixed_token
      add "openai_key", "credential", /(?<![A-Za-z0-9_\-])sk-(?<s>[A-Za-z0-9]{48})(?![A-Za-z0-9_\-])/, anchors: ["sk-"], validator: :mixed_token
      add "anthropic_key", "credential", /(?<![A-Za-z0-9_\-])sk-ant-(?:api|admin|oat|ort)\d\d-(?<s>[A-Za-z0-9_\-]{40,256})/, anchors: ["sk-ant-"], after: 320
      add "huggingface_token", "credential", /(?<![A-Za-z0-9_])hf_(?<s>[A-Za-z0-9]{34,40})(?![A-Za-z0-9_])/, anchors: ["hf_"]
      add "replicate_token", "credential", /(?<![A-Za-z0-9_])r8_(?<s>[A-Za-z0-9]{36,40})(?![A-Za-z0-9_])/, anchors: ["r8_"], validator: :mixed_token
      add "groq_key", "credential", /(?<![A-Za-z0-9_])gsk_(?<s>[A-Za-z0-9]{48,60})(?![A-Za-z0-9_])/, anchors: ["gsk_"]
      add "perplexity_key", "credential", /(?<![A-Za-z0-9_\-])pplx-(?<s>[A-Za-z0-9]{40,64})(?![A-Za-z0-9_\-])/, anchors: ["pplx-"]
      add "xai_key", "credential", /(?<![A-Za-z0-9_\-])xai-(?<s>[A-Za-z0-9]{60,100})(?![A-Za-z0-9_\-])/, anchors: ["xai-"]

      add "npm_token", "credential", /(?<![A-Za-z0-9_])npm_(?<s>[A-Za-z0-9]{36})(?![A-Za-z0-9_])/, anchors: ["npm_"]
      add "pypi_token", "credential", /(?<![A-Za-z0-9_\-])pypi-AgE(?<s>[A-Za-z0-9_\-]{50,512})/, anchors: ["pypi-AgE"], after: 600
      add "rubygems_key", "credential", /(?<![A-Za-z0-9_])rubygems_(?<s>[a-f0-9]{48})(?![A-Za-z0-9_])/, anchors: ["rubygems_"]
      add "crates_token", "credential", /(?<![A-Za-z0-9_])cio(?<s>[A-Za-z0-9]{32})(?![A-Za-z0-9_])/, anchors: ["cio"], before: 8, after: 48, validator: :mixed_token
      add "dockerhub_token", "credential", /(?<![A-Za-z0-9_])dckr_(?:pat|oat)_(?<s>[A-Za-z0-9_\-]{27,64})/, anchors: ["dckr_"]
      add "terraform_cloud_token", "credential", /(?<![A-Za-z0-9])[A-Za-z0-9]{14}\.atlasv1\.(?<s>[A-Za-z0-9_\-=]{60,128})/, anchors: [".atlasv1."]
      add "vault_token", "credential", /(?<![A-Za-z0-9_])hv[sbr]\.(?<s>[A-Za-z0-9_\-]{24,256})/, anchors: ["hvs.", "hvb.", "hvr."], validator: :mixed_token
      add "vault_token", "credential",
          /vault[A-Za-z_\- ]{0,16}token["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>s\.[A-Za-z0-9]{24})(?![A-Za-z0-9])/i,
          anchors: ["vault"], fold: true, validator: :secretish
      add "doppler_token", "credential", /(?<![A-Za-z0-9_])dp\.(?:pt|ct|sa|scim|audit|st\.[a-z0-9_\-]{2,35}|st)\.(?<s>[A-Za-z0-9]{40,44})(?![A-Za-z0-9])/, anchors: ["dp."]
      add "onepassword_service_account_token", "credential", /(?<![A-Za-z0-9_])ops_eyJ(?<s>[A-Za-z0-9+\/=_\-]{100,2048})/, anchors: ["ops_eyJ"], after: 2200
      add "tailscale_key", "credential", /(?<![A-Za-z0-9_])tskey-(?:auth|api|client|scim|webhook)-(?<s>[A-Za-z0-9]{6,32}-[A-Za-z0-9]{16,64})/, anchors: ["tskey-"]
      add "ngrok_token", "credential",
          /ngrok[^\n]{0,40}?(?:authtoken|token|api_?key)["']?\s{0,4}(?:=>|[:= ])\s{0,4}["']?(?<v>[A-Za-z0-9]{20,32}_[A-Za-z0-9]{20,32})(?![A-Za-z0-9])/i,
          anchors: ["ngrok"], fold: true, validator: :secretish
      add "sentry_token", "credential", /(?<![A-Za-z0-9_])sntry(?:u_(?<s>[a-f0-9]{64})|s_eyJ[A-Za-z0-9+\/=_\-]{40,512})/, anchors: ["sntryu_", "sntrys_"]
      add "datadog_key", "credential",
          /(?:datadog[A-Za-z_\-]{0,16}(?:api|app)_?key|\bDD_(?:API|APP(?:LICATION)?)_KEY)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>[a-f0-9]{40}|[a-f0-9]{32})(?![A-Za-z0-9])/i,
          anchors: ["datadog", "dd_a"], fold: true
      add "newrelic_key", "credential", /(?<![A-Za-z0-9_])(?:NRAK-[A-Z0-9]{27}|NRJS-[a-f0-9]{19}|[a-f0-9]{36}NRAL)(?![A-Za-z0-9])/, anchors: ["NRAK-", "NRJS-", "NRAL"]
      add "grafana_token", "credential", /(?<![A-Za-z0-9_])(?:glsa_(?<s>[A-Za-z0-9]{32}_[a-f0-9]{8})|glc_eyJ[A-Za-z0-9+\/=]{30,512})/, anchors: ["glsa_", "glc_eyJ"]
      add "posthog_key", "credential", /(?<![A-Za-z0-9_])phx_(?<s>[A-Za-z0-9]{40,64})(?![A-Za-z0-9_])/, anchors: ["phx_"]
      add "linear_key", "credential", /(?<![A-Za-z0-9_])lin_api_(?<s>[A-Za-z0-9]{40})(?![A-Za-z0-9_])/, anchors: ["lin_api_"]
      add "notion_token", "credential", /(?<![A-Za-z0-9_])(?:secret_(?<s>[A-Za-z0-9]{43})|ntn_[A-Za-z0-9]{40,60})(?![A-Za-z0-9_])/, anchors: ["secret_", "ntn_"], validator: :mixed_token
      add "figma_token", "credential", /(?<![A-Za-z0-9_])fig[dou]_(?<s>[A-Za-z0-9_\-]{40,128})/, anchors: ["figd_", "figo_", "figu_"], validator: :mixed_token
      add "airtable_token", "credential", /(?<![A-Za-z0-9_])pat[A-Za-z0-9]{14}\.(?<s>[a-f0-9]{64})(?![A-Za-z0-9])/, anchors: ["pat"], before: 8, after: 96

      add "jwt", "credential", /(?<![A-Za-z0-9_\-])(?<v>eyJ[A-Za-z0-9_\-]{8,2048}\.(?<s>[A-Za-z0-9_\-]{4,4096}\.[A-Za-z0-9_\-]{10,1024}))/, anchors: ["eyJ"], after: 7400, validator: :jwt

      add "database_url", "credential",
          /(?:postgres(?:ql)?|mysql2?|mariadb|mongodb(?:\+srv)?|rediss?|amqps?|mssql|sqlserver):\/\/(?<user>[^\s\/:@'"`]{0,64}):(?<v>[^\s\/@'"`]{3,256})@(?<host>[A-Za-z0-9.\-\[\]_]{1,253})/,
          anchors: ["://"], before: 24, validator: :url_password
      add "url_password", "credential",
          /(?<![A-Za-z0-9])[A-Za-z][A-Za-z0-9+.\-]{1,20}:\/\/(?<user>[^\s\/:@'"`]{0,64}):(?<v>[^\s\/@'"`]{3,256})@(?<host>[A-Za-z0-9.\-\[\]_]{1,253})/,
          anchors: ["://"], before: 24, validator: :url_password

      add "http_authorization", "credential",
          /authorization["']?\]?\s{0,4}(?:=>|[:=,])\s{0,4}["']?(?:bearer|basic|token|apikey)[ \t]{1,4}(?<v>[A-Za-z0-9._~+\/=\-]{16,4096})/i,
          anchors: ["authorization"], fold: true, after: 4200, validator: :secretish
      add "http_cookie", "credential", /(?<![A-Za-z_])(?:set-)?cookie["']?[ \t]{0,4}:[ \t]{0,4}["']?(?<v>[^\n"']{16,4096})/i,
          anchors: ["cookie"], fold: true, after: 4200, validator: :cookie

      add "netrc_password", "credential", /\bmachine[ \t]+\S{1,253}\s{1,40}login[ \t]+\S{1,253}\s{1,40}password[ \t]+(?<v>\S{4,256})/, anchors: ["machine"]
      add "pgpass_password", "credential", /^[^:\n#]{1,253}:(?:\d{1,5}|\*):[^:\n]{1,128}:[^:\n]{1,128}:(?<v>[^\r\n]{4,256})/, path: /(?:\A|\/)\.?pgpass(?:\.conf)?\z/
      add "npmrc_auth", "credential", /(?:_authToken|(?:^|:)(?:_auth|_password))[ \t]{0,4}=[ \t]{0,4}["']?(?<v>[A-Za-z0-9+\/=_\-]{16,512})/, anchors: ["_auth", "_password"], validator: :npm_auth
      add "pypirc_password", "credential", /^[ \t]{0,8}password[ \t]{0,4}[:=][ \t]{0,4}(?<v>\S{6,512})/, anchors: ["password"], path: /(?:\A|\/)\.pypirc\z/
      add "docker_config_auth", "credential", /"auth"[ \t]{0,4}:[ \t]{0,4}"(?<v>[A-Za-z0-9+\/=]{12,1024})"/, anchors: ["\"auth\""], validator: :docker_auth

      add "shadow_hash", "credential", /^[a-z_][A-Za-z0-9_.\-]{0,31}:(?<v>\$(?:1|5|6|y|gy|7)\$[^:\n]{8,200}):\d{0,8}:/, anchors: [":$"], before: 48, after: 260, validator: :hashed
      add "htpasswd_hash", "credential", /^[^:\s]{1,64}:(?<v>\$apr1\$[^$\s]{1,16}\$[.\/A-Za-z0-9]{22}|\{SHA\}[A-Za-z0-9+\/]{27}=)/, anchors: [":$apr1$", ":{SHA}"], before: 80, validator: :hashed
      add "bcrypt_hash", "credential", /(?<v>\$2[abxy]\$\d\d\$[.\/A-Za-z0-9]{53})(?![.\/A-Za-z0-9])/, anchors: ["$2a$", "$2b$", "$2x$", "$2y$"], validator: :hashed
      add "argon2_hash", "credential", /(?<v>\$argon2(?:id|i|d)\$v=\d{1,3}\$m=\d{1,9},t=\d{1,4},p=\d{1,4}\$[A-Za-z0-9+\/]{8,128}\$[A-Za-z0-9+\/]{16,512})/, anchors: ["$argon2"], validator: :hashed
      add "scrypt_hash", "credential", /(?<v>\$scrypt\$ln=\d{1,3},r=\d{1,4},p=\d{1,4}\$[A-Za-z0-9+\/.]{8,128}\$[A-Za-z0-9+\/.]{16,512})/, anchors: ["$scrypt$"], validator: :hashed

      add "wif_private_key", "private_key", /(?<![A-Za-z0-9])(?<v>[5KL][1-9A-HJ-NP-Za-km-z]{50,51})(?![A-Za-z0-9])/, validator: :wif
      add "wallet_private_key", "private_key",
          /(?:wallet|eth(?:ereum)?|crypto|account)[A-Za-z_\- ]{0,16}(?:private[_\- ]?key|priv_?key|secret[_\- ]?key)["']?\s{0,4}(?:=>|[:=])\s{0,4}["']?(?<v>(?:0x)?[a-fA-F0-9]{64})(?![A-Za-z0-9])/i,
          anchors: ["priv", "secret"], fold: true
      add "seed_phrase", "private_key",
          /(?:seed[ _\-]?phrase|mnemonic|recovery[ _\-]?phrase)["']?[ \t]{0,4}(?:is[ \t]+)?(?:=>|[:=])\s{0,8}["']?(?<v>[a-z]{3,8}[a-z ]{30,240})/i,
          anchors: ["seed", "mnemonic", "recovery"], fold: true, validator: :seed_phrase

      add "payment_card", "financial", /(?<![A-Za-z0-9._\-])(?<v>\d{4}[ \-]\d{4}[ \-]\d{4}[ \-]\d{4}(?:[ \-]\d\d\d)?|\d{4}[ \-]\d{6}[ \-]\d{4,5}|\d{13,19})(?![A-Za-z0-9_]|[.\-]\d)/,
          numeric: true, validator: :card, confidence: 0.9
      add "iban", "financial", /(?<![A-Za-z0-9])(?<v>[A-Z]{2}\d{2}[A-Z0-9 ]{11,40})/, validator: :iban
      add "us_routing_number", "financial",
          /(?:\brouting(?:[ _\-]?(?:transit[ _\-]?)?(?:number|num|no\.?|#))?|\baba(?:[ _\-]?(?:number|no\.?|#))?\b|\brtn\b)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>\d{9})(?![A-Za-z0-9])/i,
          anchors: ["routing", "aba", "rtn"], fold: true, validator: :routing, severity: "medium", confidence: 0.85
      add "bank_account_number", "financial",
          /(?:\bbank[ _\-]?account(?:[ _\-]?(?:number|num|no\.?|#))?|\baccount[ _\-]?(?:number|no\.|#)|\bacct[ _\-]?(?:number|num|no\.?|#)?)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>\d{6,17})(?![A-Za-z0-9\-])/i,
          anchors: ["account", "acct"], fold: true, validator: :account, confidence: 0.8
      add "swift_code", "financial",
          /\b(?:[Ss][Ww][Ii][Ff][Tt]|[Bb][Ii][Cc])(?:[ _\/\-]?(?:[Bb][Ii][Cc]|[Cc]ode|CODE))?["']?[ \t]{0,4}[:#=][ \t]{0,4}["']?(?<v>[A-Z]{6}[A-Z0-9]{2}(?:[A-Z0-9][A-Z0-9][A-Z0-9])?)(?![A-Za-z0-9])/,
          anchors: ["swift", "bic"], fold: true, validator: :swift, severity: "medium", confidence: 0.8

      add "us_ssn", "government_id",
          /(?:\bssn\b|social[ _\-]security(?:[ _\-]?(?:number|num|no\.?|#))?)["']?[ \t]{0,4}(?:is[ \t]+)?[:#=]?[ \t]{0,4}["']?(?<v>\d{3}[ \-]?\d{2}[ \-]?\d{4})(?![A-Za-z0-9])/i,
          anchors: ["ssn", "social"], fold: true, validator: :ssn
      add "us_itin", "government_id",
          /(?:\bitin\b|taxpayer[ _\-]identification(?:[ _\-]?(?:number|no\.?|#))?)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>9\d{2}[ \-]?\d{2}[ \-]?\d{4})(?![A-Za-z0-9])/i,
          anchors: ["itin", "taxpayer"], fold: true, validator: :itin
      add "us_ssn", "government_id", /(?<![A-Za-z0-9\-._])(?<v>\d{3}-\d{2}-\d{4})(?![A-Za-z0-9\-_])/, numeric: true, validator: :ssn, confidence: 0.65
      add "us_itin", "government_id", /(?<![A-Za-z0-9\-._])(?<v>9\d{2}-\d{2}-\d{4})(?![A-Za-z0-9\-_])/, numeric: true, validator: :itin, confidence: 0.65
      add "canadian_sin", "government_id",
          /(?:\bsin\b[ \t]{0,4}(?:number|no\.?|#|:)|social[ _\-]insurance(?:[ _\-]?(?:number|num|no\.?|#))?)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>\d{3}[ \-]?\d{3}[ \-]?\d{3})(?![A-Za-z0-9])/i,
          anchors: ["sin", "social insurance", "social_insurance"], fold: true, validator: :sin
      add "uk_nino", "government_id", /(?<![A-Za-z0-9])(?<v>[A-CEGHJ-PR-TW-Z][A-CEGHJ-NPR-TW-Z] \d{2} \d{2} \d{2} [A-D])(?![A-Za-z0-9])/, numeric: true, before: 16, validator: :nino, confidence: 0.8
      add "uk_nino", "government_id",
          /(?:\bnino\b|national[ _\-]insurance(?:[ _\-]?(?:number|no\.?|#))?|\bni[ _\-]number)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>[A-CEGHJ-PR-TW-Z][A-CEGHJ-NPR-TW-Z] ?\d{2} ?\d{2} ?\d{2} ?[A-D])(?![A-Za-z0-9])/i,
          anchors: ["nino", "insurance", "ni number", "ni_number"], fold: true, validator: :nino
      add "aadhaar_number", "government_id",
          /(?:aadhaa?r|uidai)(?:[ _\-]?(?:number|num|no\.?|#|id))?["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>\d{4}[ \-]?\d{4}[ \-]?\d{4})(?![A-Za-z0-9])/i,
          anchors: ["aadhaar", "aadhar", "uidai"], fold: true, validator: :aadhaar
      add "passport_number", "government_id",
          /\bpassport(?:[ _\-]?(?:number|num|no\.?|#))?["']?[ \t]{0,4}(?:is[ \t]+)?[:#=]?[ \t]{0,4}["']?(?<v>[A-Z]{0,2}\d{6,9})(?![A-Za-z0-9])/i,
          anchors: ["passport"], fold: true, validator: :document_number, confidence: 0.85
      add "drivers_license_number", "government_id",
          /(?:\bdriver'?s?[ _\-]licen[cs]e|\bdriving[ _\-]licen[cs]e|\bDL[ _\-](?=n|#))(?:[ _\-]?(?:number|num|no\.?|#))?["']?[ \t]{0,4}(?:is[ \t]+)?[:#=]?[ \t]{0,4}["']?(?<v>[A-Z]{0,5}\d[A-Z0-9\-]{4,18})(?![A-Za-z0-9])/i,
          anchors: ["licen", "dl n", "dl #", "dl_n", "dl-n"], fold: true, validator: :document_number, confidence: 0.85
      add "eu_vat_number", "government_id",
          /\bVAT(?:[ _\-]?(?:registration[ _\-]?)?(?:number|num|no\.?|#|id))?["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>(?:AT|BE|BG|CY|CZ|DE|DK|EE|EL|ES|FI|FR|GB|HR|HU|IE|IT|LT|LU|LV|MT|NL|PL|PT|RO|SE|SI|SK) ?[A-Z0-9]{0,2}\d{7,12}[A-Z0-9]{0,3})(?![A-Za-z0-9])/i,
          anchors: ["vat"], fold: true, validator: :vat, severity: "medium", confidence: 0.8

      add "medical_record_number", "health",
          /(?:\bMRN\b|medical[ _\-]record(?:[ _\-]?(?:number|num|no\.?|#|id))?)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>[A-Z]{0,4}-?\d[A-Z0-9\-]{4,14})(?![A-Za-z0-9])/i,
          anchors: ["mrn", "medical"], fold: true, validator: :document_number, confidence: 0.85
      add "npi_number", "health",
          /(?:\bNPI\b|national[ _\-]provider[ _\-]identifier)(?:[ _\-]?(?:number|num|no\.?|#))?["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>[12]\d{9})(?![A-Za-z0-9])/i,
          anchors: ["npi", "provider"], fold: true, validator: :npi, severity: "medium", confidence: 0.85
      add "icd10_code", "health",
          /(?<label>\bICD[\-_ ]?10(?:[\-_ ]?CM)?|\bdiagnosis(?:[_ ]code)?|\bdx\b)(?:[_ ]code)?["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>(?-i:[A-TV-Z]\d[0-9A-Z](?:\.[0-9A-Z]+)?))(?![A-Za-z0-9_])/i,
          anchors: ["icd", "diagnosis", "dx"], fold: true, validator: :icd, digest: false, confidence: 0.75
      add "diagnosis_statement", "health",
          /(?<v>(?:\b(?:[Pp]atient|[Mm]r\.|[Mm]rs\.|[Mm]s\.)[ \t]{1,3}[A-Z][a-z'\-]{1,20}(?:[ \t][A-Z][a-z'\-]+)?|\b[A-Z][a-z'\-]{1,20}[ \t][A-Z][a-z'\-]{1,20}(?=[ \t](?:was|is|has|had)[ \t]))[^.\n]{0,80}?\b(?:diagnosed with|diagnosis of|suffers from|tested positive for|prescribed|admitted for|treated for|HIV[ \-]positive)\b[^.\n]{0,60})/,
          anchors: ["diagnos", "suffers from", "tested positive", "prescribed", "admitted for", "treated for", "HIV"], before: 200, after: 120, validator: :person_phrase, confidence: 0.75

      add "student_id", "education",
          /\bstudent[ _\-]?(?:id|identifier|number|num|no\.|#)["']?[ \t]{0,4}[:#=]?[ \t]{0,4}["']?(?<v>[A-Z]{0,3}\d{5,12})(?![A-Za-z0-9])/i,
          anchors: ["student"], fold: true, validator: :document_number, severity: "medium", confidence: 0.85
      add "student_grade", "education",
          /(?<v>\b[Ss]tudent[ \t]{1,3}[A-Z][a-z'\-]{1,20}(?:[ \t][A-Z][a-z'\-]+)?[^.\n]{0,60}?\b(?:final grade|grade of|GPA|received an?|earned an?|failed)\b[ \t]{0,3}(?:[:=]|of|is|was)?[ \t]{0,3}(?:[A-F][+\-]?(?![A-Za-z])|\d{1,3}(?:\.\d+)?%?|the[ \t](?:course|class|exam))[^.\n]{0,40})/,
          anchors: ["tudent"], before: 40, after: 240, validator: :person_phrase, severity: "medium", confidence: 0.75
      add "student_accommodation", "education",
          /(?<v>(?:\b[Ss]tudent[ \t]{1,3}[A-Z][a-z'\-]{1,20}(?:[ \t][A-Z][a-z'\-]+)?|\b[A-Z][a-z'\-]{1,20}[ \t][A-Z][a-z'\-]{1,20}(?=[ \t](?:has|receives|requires|needs|was granted|is entitled)))[^.\n]{0,60}?\b(?:extended time|IEP|504 plan|(?:testing|disability|exam|learning) accommodations?)\b[^.\n]{0,40})/,
          anchors: ["extended time", "IEP", "504 plan", "accommodation"], before: 200, after: 120, validator: :person_phrase, severity: "medium", confidence: 0.75

      add "confidential_marking", "confidential",
          /^[ \t#*>=_|\[\(\-]{0,12}(?<v>(?i:(?:strictly |company )?confidential(?: and (?:proprietary|privileged))?|privileged (?:and|&) confidential|attorney[\- ]client privileged?(?: (?:and|&) confidential)?|attorney work product|internal(?: use)? only|trade secrets?|do not distribute|not for distribution))(?=[ \t*=_|\]\)\-]{0,12}(?:\r?$|[:!.][ \t*]{0,4}\r?$)|[ \t]{1,4}(?:[\-|\/]|\xE2\x80[\x93\x94])[ \t])/n,
          anchors: ["confidential", "internal", "privileged", "work product", "trade secret", "distribut"], fold: true, before: 80, after: 160,
          validator: :marking, digest: false, severity: "medium", confidence: 0.7
      add "nda_embargo_line", "confidential",
          /^[ \t#*>=_|\[\(\-]{0,12}(?<v>(?:SUBJECT TO|UNDER|COVERED BY)[ \t](?:AN[ \t])?(?:NDA|NON-DISCLOSURE AGREEMENT|EMBARGO)|NDA[ \t](?:REQUIRED|ONLY|MATERIAL)|EMBARGOED(?:[ \t]UNTIL[ \t][A-Z0-9 ,:\-\/]+)?)(?=[ \t*=_|\]\)\-.!:]{0,12}\r?$)/,
          anchors: ["NDA", "EMBARGO", "NON-DISCLOSURE"], before: 80, after: 160, validator: :marking, digest: false, severity: "medium", confidence: 0.7

      add "email_address", "personal", /(?<![A-Za-z0-9._%+\-\/:])(?<v>[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9][A-Za-z0-9.\-]{0,250}\.[A-Za-z]{2,24})(?![A-Za-z0-9_\-]|:[A-Za-z0-9~\/])/,
          anchors: ["@"], before: 72, after: 280, validator: :email, severity: "medium", confidence: 0.7
      add "phone_number", "personal", /(?<![A-Za-z0-9.\-_+])(?<v>\([2-9]\d{2}\) ?[2-9]\d{2}[ .\-]\d{4}|[2-9]\d{2}-[2-9]\d{2}-\d{4}|[2-9]\d{2}\.[2-9]\d{2}\.\d{4})(?![A-Za-z0-9_]|[.\-]\d)/,
          numeric: true, validator: :phone, severity: "medium", confidence: 0.7
      add "phone_number", "personal", /(?<![A-Za-z0-9.\-_])(?<v>\+[1-9]\d{0,2}[ .\-]?\(?\d{1,4}\)?[ .\-]?\d{2,4}[ .\-]?\d{2,4}(?:[ .\-]?\d\d?\d?\d?)?)(?![A-Za-z0-9_]|[.\-]\d)/,
          numeric: true, validator: :phone, severity: "medium", confidence: 0.7
      add "street_address", "personal",
          /(?<![A-Za-z0-9.\-_])(?<v>\d{1,5}[ \t]{1,2}[A-Z][A-Za-z' \t]{1,40}?[ \t](?:Street|St|Avenue|Ave|Road|Rd|Boulevard|Blvd|Lane|Ln|Drive|Dr|Court|Ct|Way|Place|Pl|Terrace|Circle|Crescent|Close|Highway|Parkway))(?![A-Za-z0-9])/,
          anchors: [" Street", " St", " Avenue", " Ave", " Road", " Rd", " Boulevard", " Blvd", " Lane", " Ln", " Drive", " Dr", " Court", " Ct", " Way", " Place", " Pl", " Terrace", " Circle", " Crescent", " Close", " Highway", " Parkway"],
          before: 56, after: 16, validator: :street, severity: "medium", confidence: 0.65
      add "date_of_birth", "personal",
          /(?:\bdob\b|date[ _\-]of[ _\-]birth|birth[ _\-]?date|\bborn(?: on)?\b)["']?[ \t]{0,4}[:=\-]?[ \t]{0,4}["']?(?<v>(?:19|20)\d\d-\d\d-\d\d|\d{1,2}[\/.]\d{1,2}[\/.](?:19|20)\d\d|(?:\d\d?[ \t])?(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]{0,6}\.?[ \t](?:\d\d?,?[ \t])?(?:19|20)\d\d)(?![A-Za-z0-9])/i,
          anchors: ["dob", "birth", "born"], fold: true, validator: :person_phrase, severity: "medium", confidence: 0.8
      add "coordinates", "personal",
          /(?:\bcoordinates?|\bgps|\blocation|\blatlng|\blat[, _\/]{1,3}l(?:on|ng))["']?[ \t]{0,4}[:=]?[ \t]{0,4}[\[\(]?[ \t]{0,2}(?<v>-?\d{1,2}\.\d{4,12}[ \t]{0,2},[ \t]{0,2}-?\d{1,3}\.\d{4,12})(?![A-Za-z0-9])/i,
          anchors: ["coordinate", "gps", "location", "lat"], fold: true, validator: :coordinates, severity: "medium", confidence: 0.7
      add "coordinates", "personal",
          /\blat(?:itude)?["']?[ \t]{0,4}[:=][ \t]{0,4}(?<v>-?\d{1,2}\.\d{4,12}[\s\S]{0,30}?\bl(?:on|ng|ongitude)["']?[ \t]{0,4}[:=][ \t]{0,4}-?\d{1,3}\.\d{4,12})/i,
          anchors: ["lat"], fold: true, validator: :coordinates, severity: "medium", confidence: 0.7

      add "secret_assignment", "credential",
          /(?<name>(?:password|passwd|secret|token|api[_\-]?key|api[ ]key|private[_\-]?key|client[_\-]?secret|credential)[A-Za-z0-9_.\-]{0,40})["']?\]?[ \t]{0,8}(?:=>|:=|=|:)[ \t]{0,8}(?:"(?<v>[^"\n]{12,512})"|'(?<v2>[^'\n]{12,512})'|(?<v3>[^\s"',;<>`&|]{12,512}))/i,
          anchors: ["password", "passwd", "secret", "token", "api_key", "api-key", "apikey", "api key", "private_key", "private-key", "privatekey", "credential"],
          fold: true, before: 16, after: 640, validator: :generic, confidence: 0.75, generic: true

      ALL = LIST.freeze
    end
  end
end
