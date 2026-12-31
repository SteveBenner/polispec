#!/usr/bin/env ruby
# SPDX-License-Identifier: MIT
# frozen_string_literal: true

require "digest"
require "json"

module Polispec
  module Exfil
    module Validators
      PLACEHOLDER_WORDS = %w[
        example changeme change_me change-me xxxx your- your_ yourpassword yourtoken yourkey yoursecret dummy sample
        placeholder redacted fake foobar notasecret not-a-secret replaceme replace_me replace-me insert_ process.env
        os.environ getenv env\[ ... ****
      ].freeze
      INTERPOLATION = /\$\{|\{\{|\#\{|%\{|%\(|\{[A-Za-z_][A-Za-z0-9_.]*\}|<[A-Za-z_ \-]{2,40}>|\A\$[A-Za-z_(]|\A%[A-Za-z_]+%\z/.freeze
      DOCUMENTED_KEY_DIGESTS = %w[
        ca7459e2b26776de081b9a07e40227fd6cff232a1e3233ff6b6aa6d036ca9981 584b27d64ebc1b3341f7fc9a9c3f1a54422e9a1ca3079fd5531d9f489219f8d0
      ].freeze
      WELL_KNOWN_ADDRESSES = ["Temple Place", "Franklin Street", "Franklin St", "Mass Ave"].freeze
      CAMEL_WORD = /[A-Z][a-z]{2,}/.freeze
      ATTRIBUTE_CHAIN = /\A[A-Za-z_][\w.]*\.[A-Za-z_]\w*\z/.freeze
      SNAKE_NAME = /\A[a-z][a-z0-9_]*_[a-z0-9]+\z/.freeze
      URL_NOISE = /[\[\]{}<>\\^]/.freeze
      WEAK_PASSWORDS = %w[password passwd pass secret token admin root postgres guest default none null].freeze
      CHECKSUM_LINE = /\b(?:sha\d{0,3}|md5|checksum|integrity|digest|subresource|commit|rev(?:ision)?|oid|etag|fingerprint)\b|sha\d{3}-/i.freeze
      UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/.freeze
      NON_SECRET_NAME = /(?:path|file|dir|url|uri|name|env|field|header|type|regex|pattern|prefix|suffix|length|ttl|expiry|expires?|endpoint|location|label|class|mode|count|limit|method|format)\z|public/i.freeze
      CARD_SHAPE = /\A(?:\d{13,19}|\d{4}[ \-]\d{4}[ \-]\d{4}[ \-]\d{4}(?:[ \-]\d\d\d)?|\d{4}[ \-]\d{6}[ \-]\d{4,5})\z/.freeze
      IBAN_LENGTHS = {
        "AD" => 24, "AE" => 23, "AL" => 28, "AT" => 20, "AZ" => 28, "BA" => 20, "BE" => 16, "BG" => 22, "BH" => 22,
        "BR" => 29, "CH" => 21, "CR" => 22, "CY" => 28, "CZ" => 24, "DE" => 22, "DK" => 18, "DO" => 28, "EE" => 20,
        "EG" => 29, "ES" => 24, "FI" => 18, "FO" => 18, "FR" => 27, "GB" => 22, "GE" => 22, "GI" => 23, "GL" => 18,
        "GR" => 27, "GT" => 28, "HR" => 21, "HU" => 28, "IE" => 22, "IL" => 23, "IS" => 26, "IT" => 27, "JO" => 30,
        "KW" => 30, "KZ" => 20, "LB" => 28, "LI" => 21, "LT" => 20, "LU" => 20, "LV" => 21, "MC" => 27, "MD" => 24,
        "ME" => 22, "MK" => 19, "MR" => 27, "MT" => 31, "MU" => 30, "NL" => 18, "NO" => 15, "PK" => 24, "PL" => 28,
        "PS" => 29, "PT" => 25, "QA" => 29, "RO" => 24, "RS" => 22, "SA" => 24, "SE" => 24, "SI" => 19, "SK" => 24,
        "SM" => 27, "TN" => 24, "TR" => 26, "UA" => 29, "VG" => 24, "XK" => 20
      }.freeze
      COUNTRY_CODES = (IBAN_LENGTHS.keys + %w[US CA AU NZ JP CN HK SG IN ZA MX AR KR TW TH MY ID PH VN RU NG KE]).freeze
      BASE58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
      VERHOEFF_D = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9], [1, 2, 3, 4, 0, 6, 7, 8, 9, 5], [2, 3, 4, 0, 1, 7, 8, 9, 5, 6],
        [3, 4, 0, 1, 2, 8, 9, 5, 6, 7], [4, 0, 1, 2, 3, 9, 5, 6, 7, 8], [5, 9, 8, 7, 6, 0, 4, 3, 2, 1],
        [6, 5, 9, 8, 7, 1, 0, 4, 3, 2], [7, 6, 5, 9, 8, 2, 1, 0, 4, 3], [8, 7, 6, 5, 9, 3, 2, 1, 0, 4],
        [9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
      ].freeze
      VERHOEFF_P = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9], [1, 5, 7, 6, 2, 8, 3, 0, 9, 4], [5, 8, 0, 3, 7, 9, 6, 1, 4, 2],
        [8, 9, 1, 6, 0, 4, 3, 5, 2, 7], [9, 4, 5, 3, 1, 2, 6, 8, 7, 0], [4, 2, 8, 6, 5, 7, 3, 9, 0, 1],
        [2, 7, 9, 3, 8, 0, 6, 4, 1, 5], [7, 0, 4, 6, 9, 1, 3, 2, 5, 8]
      ].freeze
      EXAMPLE_NUMBER_DIGESTS = %w[
        9bbef19476623ca56c17da75fd57734dbf82530686043a6e491c6d71befe8f6e 477bba133c182267fe5f086924abdc5db71f77bfc27f01f2843f2cdc69d89f05
        acd08f29a41f2e55ab0c4f774b1562b03ff01a905ed5b100f4facd43af572b1b 68594afe9c9cda525f6aca7a7316ca06c9db4952ba6f5217944581dc4a07e0b6
        dd13cdf9af9dd3baf46ce96aecd7163cabf381ccb21e63f15f0fa10b1c663fa9 253da55d8a05e361b2e41c28728129909ed9a235632f2c9100ea5e827e396db7
        2f725bbd1f405a1ed0336abaf85ddfeb6902a9984a76fd877c3b5cc3b5085a82 304945e91de3deff52a61d08733141d72dd42ec9d47972f1060534d54c0c7f90
        576c15a8072461c216efb9bd7306a6fc6039b43a6763c4c1a05930a2dd7b788f 3a134ef77d4e2e4cdad2d2945ff1f76c1a23296c93c851f6244220a8cedea130
        53a8fc816e63b7a5ccd17aaff93f28bcf13abbf418209dcd93947722d7c326ba 273476b83f26d858e3e62e1fc042e06961ed9229a428156d7ccfa096297267ff
        19ff47cc8024c133d5845d3f8938caca289929031e7d508c3adf7adff177f0c2 d8086d483c15c711ebba19f966b97d3c2adcba74025ff8d7e07c3698c9531deb
        51a4ae4c6ae999146474a67cbcb3b05fbcf4c17ab683043a066459da95513ea8 f41e7ca4a3d71c4f047581f2ae2d6a8dbb8c58e51a020fa227edc724474aab6e
        1c9d38ed26cd808fa3b02b9b3b988a7caf474e2e42d95789c0fe07e267c80d8f d79449f462cec9af0d857c3e1af888d4fa8bbdaa511b9eaaafcd2805c4ea6471
        7cbcc57fc39e4317fa8d55bb2d442f829f0c21ffa4c4683c48e7263faf1a871a 8115c48aa9e937af2d81c3750dba9c8189ec5bfe8dc3e4d0df4464aa3e78a366
        b462bf54e510b0fe41441be2bf1a232aff0b8f7e05e24780574e8748eaceb20a 17b6724fbba7dbba473924d2943f03235d9d740bcb5489e885d4232f34820baa
      ].freeze
      EXAMPLE_IBAN_DIGESTS = %w[
        45c755c9e88ba16735daa1e465dde67bfcb209ea707ea9955ebb853683b8a248 5488b036f43dca672fa2b95bf5dbb2a3674f433a2d051c5003fbe5eb0ef115cc
        339f85069d056503edab4f4fc87e144d0140fc53a58a8d801b078578272e4dff faf7e1c0107370ff6f5d03205da7d8ae41ba8e22b31e94b986a65210075d9a1d
        cb2609a461853b2a8da2f9392168c656488985655c10715585be40662cb0f9e9 701502320c05f830e08c212f53ec9c540c1a45ce59b1abc51eb0685778bb5998
      ].freeze
      NOT_PERSON_LOCALS = %w[
        noreply no-reply donotreply do-not-reply git support info admin administrator security hello contact sales help
        root postmaster webmaster abuse billing team notifications notification mailer-daemon hostmaster privacy legal
        press jobs careers office marketing service user you name me email someone first.last john.doe jane.doe
      ].freeze
      FILE_TLDS = %w[
        png jpg jpeg gif svg webp ico js jsx ts tsx rb py css scss html htm md txt json yml yaml toml sh service timer
        socket mount target path slice scope lock log conf so local internal lan localhost test invalid example
      ].freeze
      ARMOR_MARGIN = /\A[ \t]*(?:\d+[ \t]*(?:\xE2\x86\x92|[\t:|])|[>|#*\-])?[ \t]*/n.freeze
      ARMOR_HEADER = /\A[A-Za-z][A-Za-z\-]{2,24}: /.freeze
      SEED_STOPWORDS = %w[the and for are with from your will].freeze

      module_function

      def entropy(text)
        return 0.0 if text.empty?

        length = text.bytesize.to_f
        counts = Hash.new(0)
        text.each_byte { |byte| counts[byte] += 1 }
        counts.values.reduce(0.0) { |sum, count| sum - (count / length) * Math.log2(count / length) }
      end

      def sequential?(text)
        return false if text.bytesize < 6

        bytes = text.downcase.bytes
        steps = bytes.each_cons(2).count { |left, right| (right - left).abs == 1 || (left == 57 && right == 48) }
        steps >= (bytes.size - 1) * 0.7
      end

      def repeated?(text)
        text.bytesize >= 6 && text.downcase.bytes.uniq.size <= 2
      end

      def published?(value, digests)
        digests.include?(Digest::SHA256.hexdigest(value.to_s))
      end

      def placeholder?(text)
        lowered = text.downcase
        return true if PLACEHOLDER_WORDS.any? { |word| lowered.include?(word) }
        return true if text.match?(INTERPOLATION) || published?(text, DOCUMENTED_KEY_DIGESTS)

        repeated?(text) || sequential?(text)
      end

      def capture(match, name)
        match.names.include?(name.to_s) ? match[name] : nil
      end

      def token(value, match, _line)
        tail = capture(match, :s) || value
        !placeholder?(value) && !repeated?(tail) && !sequential?(tail)
      end

      def hashed(value, _match, _line)
        !repeated?(value) && !value.downcase.include?("example") && !value.include?("...")
      end

      def mixed_token(value, match, line)
        token(value, match, line) && value.match?(/\d/) && value.match?(/[a-z]/) && value.match?(/[A-Z]/)
      end

      def secretish(value, match, line)
        return false unless token(value, match, line)
        return false unless value.match?(/\d/) || (value.match?(/[a-z]/) && value.match?(/[A-Z]/))
        return false if value.match?(/\A\h+\z/) && line.match?(CHECKSUM_LINE)

        entropy(value) >= 3.0
      end

      def wordy?(value)
        parts = value.split(/[\-_.:\/ ]+|(?<=[a-z])(?=[A-Z])/)
        parts.all? { |part| part.match?(/\A(?:[A-Za-z]{1,24}|\d{1,4}|v\d{1,3})\z/) }
      end

      def code_reference?(value)
        return false if value.match?(/[!@#$%^&*+=?~\-\/]/)

        return true if value.match?(ATTRIBUTE_CHAIN) || value.match?(SNAKE_NAME)

        return false if value.scan(/\d+/).size > 1

        words = value.scan(CAMEL_WORD)
        words.any? { |word| word.length >= 5 } && words.sum(&:length) * 2 >= value.length
      end

      def npm_auth(value, match, line)
        value.match?(/\d/) && secretish(value, match, line)
      end

      def generic(value, match, line)
        name = capture(match, :name).to_s
        return false if name.match?(NON_SECRET_NAME)
        return false if value.bytesize < 12 || placeholder?(value)
        return false if value.match?(/\s|::|:\/\/|\A[\/~]|\A\.{1,2}\/|\A[@&*\-]|[()\[\]{}]|\\[dwsb.]/)
        return false if value.match?(UUID) || value.match?(/\Asha\d{3}[\-:]/i)
        return false if capture(match, :v3) && code_reference?(value)

        if value.match?(/\A\h+\z/)
          return false if value.bytesize == 40 || line.match?(CHECKSUM_LINE)

          return value.match?(/\d/) && value.match?(/[a-fA-F]/) && entropy(value) >= 3.0
        end
        return false if wordy?(value.gsub(/%\h\h/, "-"))

        classes = (value.match?(/\d/) && value.match?(/[A-Za-z]/)) ||
                  (value.match?(/[a-z]/) && value.match?(/[A-Z]/) && value.match?(/[!@#$%^&*+=?~]/))
        classes && entropy(value) >= 3.5
      end

      def pem(value, _match, _line)
        lines = value.gsub(/\\[rn]/, "\n").each_line.reject { |line| line.match?(/\A\s*(?:Proc-Type|DEK-Info|Version|Comment|Charset|Hash|MessageID):/) }
        body = lines.join.delete("^A-Za-z0-9+/=\n\r\t ").delete("\n\r\t ")
        return false if body.bytesize < 40 || repeated?(body) || body.downcase.include?("example")
        return false unless lines.join.match?(/[A-Za-z0-9+\/]{32}/) && entropy(body) >= 3.0

        body
      end

      def armor(value, match, line)
        label = capture(match, :label).to_s
        return false unless label.end_with?("PRIVATE KEY", "PRIVATE KEY BLOCK")

        lines = value.gsub(/\\+u003d/i, "=").gsub(/\\+[rn]/, "\n").split(/[\r\n]+/).map { |row| row.sub(ARMOR_MARGIN, "") }
        lines = lines.reject(&:empty?)
        lines = lines.map { |row| row[1..-1] } if lines.size > 1 && lines.all? { |row| row.start_with?("+") }
        headers, rows = lines.partition { |row| row.match?(ARMOR_HEADER) }
        body = rows.join(" ").split.take_while { |part| part.match?(/\A[A-Za-z0-9+\/]+={0,2}\z/) }.join
        return false unless armored?(label, body, headers)

        pem(body, match, line)
      end

      def armored?(label, body, headers)
        decoded = body.unpack1("m").to_s.b
        return false if decoded.bytesize < 30
        return decoded.start_with?("openssh-key-v1") if label.start_with?("OPENSSH")
        return decoded.getbyte(0) >= 0x80 if label.start_with?("PGP")

        decoded.getbyte(0) == 0x30 || headers.any? { |row| row.start_with?("DEK-Info") }
      end

      def cookie(value, _match, _line)
        value.scan(/([A-Za-z0-9_.\-]{2,64})=([^;\s"',]{16,2048})/) do |name, secret|
          next unless name.match?(/sess|sid|token|auth|jwt|remember|csrf|login/i)
          next if placeholder?(secret) || entropy(secret) < 3.2 || !secret.match?(/\d/)

          return secret
        end
        false
      end

      def url_password(value, match, _line)
        user = capture(match, :user).to_s
        host = capture(match, :host).to_s.downcase
        return false if placeholder?(value) || value == user || WEAK_PASSWORDS.include?(value.downcase)
        return false if value.match?(URL_NOISE) || user.match?(URL_NOISE)
        return false if value.match?(/\A[$<{\[%*]/) || value.match?(/\A(?:pw|pwd|password|pass)\d{0,3}\z/i)

        !host.match?(/(?:\A|\.)example(?:\.(?:com|org|net))?\z|\.test\z|\.invalid\z/)
      end

      def docker_auth(value, _match, _line)
        decoded = value.unpack1("m").to_s
        user, secret = decoded.split(":", 2)
        !user.to_s.empty? && !secret.to_s.empty? && decoded.bytes.all? { |byte| byte >= 32 && byte < 127 } && !placeholder?(secret)
      end

      def base64url(text)
        standard = text.tr("-_", "+/")
        (standard + "=" * ((4 - standard.bytesize % 4) % 4)).unpack1("m").to_s.force_encoding(Encoding::UTF_8)
      end

      def jwt(value, _match, _line)
        header, payload = value.split(".", 3)
        parsed = JSON.parse(base64url(header))
        return false unless parsed.is_a?(Hash) && parsed["alg"].is_a?(String)

        body = base64url(payload.to_s).b
        !(body.include?("John Doe") && body.include?("1234567890")) && !body.include?("example.com")
      rescue JSON::ParserError, ArgumentError, EncodingError
        false
      end

      def discord(value, match, line)
        identifier = base64url(value.split(".", 2).first).b
        identifier.match?(/\A\d{17,20}\z/) && token(value, match, line)
      end

      def digits(value)
        value.delete("^0-9")
      end

      def luhn?(number)
        return false if number.empty?

        sum = 0
        number.reverse.each_char.with_index do |char, index|
          digit = char.ord - 48
          digit *= 2 if index.odd?
          sum += digit > 9 ? digit - 9 : digit
        end
        (sum % 10).zero?
      end

      def issuer?(number)
        length = number.length
        two = number[0, 2].to_i
        three = number[0, 3].to_i
        four = number[0, 4].to_i
        return [13, 16, 19].include?(length) if number.start_with?("4")
        return length == 16 if two.between?(51, 55) || four.between?(2221, 2720)
        return length == 15 if two == 34 || two == 37
        return length.between?(16, 19) if four == 6011 || two == 65 || three.between?(644, 649) || two == 62
        return length == 14 if three.between?(300, 305) || two == 36 || two == 38

        four.between?(3528, 3589) && length.between?(16, 19)
      end

      def card(value, _match, _line)
        return false unless CARD_SHAPE.match?(value)
        return false if value.delete("0-9").each_char.to_a.uniq.size > 1

        number = digits(value)
        return false if published?(number, EXAMPLE_NUMBER_DIGESTS) || repeated?(number) || number.squeeze.length < 6

        issuer?(number) && luhn?(number)
      end

      def iban(value, _match, _line)
        compact = value.delete(" ")
        length = IBAN_LENGTHS[compact[0, 2]]
        return false unless length && compact.length >= length

        seen = 0
        stop = 0
        value.each_char.with_index do |char, index|
          next if char == " "

          seen += 1
          stop = index + 1
          break if seen == length
        end
        return false if value[stop] && value[stop] != " "

        candidate = value[0, stop]
        number = candidate.delete(" ")
        return false if published?(number, EXAMPLE_IBAN_DIGESTS)

        rearranged = (number[4..-1] + number[0, 4]).each_char.map { |char| char.to_i(36).to_s }.join
        rearranged.to_i % 97 == 1 ? candidate : false
      end

      def routing(value, _match, _line)
        number = digits(value)
        return false unless number.length == 9 && !repeated?(number) && !sequential?(number)

        district = number[0, 2].to_i
        return false unless district.between?(0, 12) || district.between?(21, 32) || district.between?(61, 72) || district == 80

        d = number.each_char.map(&:to_i)
        ((3 * (d[0] + d[3] + d[6]) + 7 * (d[1] + d[4] + d[7]) + (d[2] + d[5] + d[8])) % 10).zero?
      end

      def account(value, _match, _line)
        number = digits(value)
        number.length.between?(6, 17) && !repeated?(number) && !sequential?(number)
      end

      def swift(value, _match, _line)
        COUNTRY_CODES.include?(value[4, 2]) && !placeholder?(value)
      end

      def ssn_parts?(number)
        area = number[0, 3].to_i
        number.length == 9 && area != 0 && area != 666 && area < 900 && number[3, 2] != "00" && number[5, 4] != "0000"
      end

      def ssn(value, _match, _line)
        number = digits(value)
        return false if [number[0, 3], number[3, 2], number[5, 4]].all? { |part| part.to_s.squeeze.length == 1 }

        ssn_parts?(number) && !published?(number, EXAMPLE_NUMBER_DIGESTS) && !sequential?(number) && !repeated?(number)
      end

      def itin(value, _match, _line)
        number = digits(value)
        return false unless number.length == 9 && number.start_with?("9") && number[5, 4] != "0000"

        group = number[3, 2].to_i
        group.between?(50, 65) || group.between?(70, 88) || group.between?(90, 92) || group.between?(94, 99)
      end

      def sin(value, _match, _line)
        number = digits(value)
        number.length == 9 && !number.start_with?("0", "8") && !repeated?(number) && !sequential?(number) && luhn?(number)
      end

      def nino(value, _match, _line)
        compact = value.delete(" ").upcase
        !%w[BG GB NK KN TN NT ZZ].include?(compact[0, 2]) && !sequential?(compact[2, 6])
      end

      def verhoeff?(number)
        check = 0
        number.reverse.each_char.with_index { |char, index| check = VERHOEFF_D[check][VERHOEFF_P[index % 8][char.to_i]] }
        check.zero?
      end

      def aadhaar(value, _match, _line)
        number = digits(value)
        number.length == 12 && !number.start_with?("0", "1") && !repeated?(number) && !sequential?(number) && verhoeff?(number)
      end

      def document_number(value, _match, _line)
        digits(value).length >= 5 && !placeholder?(value) && !sequential?(digits(value)) && !value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
      end

      def vat(value, _match, _line)
        number = digits(value)
        number.length >= 7 && !sequential?(number) && !repeated?(number)
      end

      def npi(value, _match, _line)
        number = digits(value)
        number.length == 10 && number.start_with?("1", "2") && !sequential?(number) && luhn?("80840#{number}")
      end

      def email(value, _match, _line)
        local, domain = value.downcase.split("@", 2)
        return false if NOT_PERSON_LOCALS.include?(local) || local.start_with?("noreply", "no-reply") || placeholder?(value)
        return false if domain.match?(/(?:\A|\.)example\.(?:com|org|net)\z|\.\.|\A\d+x\./) || domain.end_with?("users.noreply.github.com")

        !FILE_TLDS.include?(domain[/[a-z]+\z/].to_s)
      end

      def phone(value, _match, _line)
        number = digits(value)
        return false unless number.length.between?(9, 15)
        return false if repeated?(number) || sequential?(number)

        !number.match?(/55501\d\d\z/)
      end

      def street(value, _match, _line)
        return false if WELL_KNOWN_ADDRESSES.any? { |known| value.include?(known) }

        words = value.split(/[ \t]+/).drop(1)
        words.size >= 2 && words.all? { |word| word.match?(/\A[A-Z]/) }
      end

      def coordinates(value, _match, _line)
        !value.include?("0.0000") && !repeated?(digits(value)) && !sequential?(digits(value))
      end

      def seed_phrase(value, _match, _line)
        words = value.split(" ")
        words = words.first(words.size - words.size % 3) if words.size > 12
        return false unless [12, 15, 18, 21, 24].include?(words.size)
        return false unless words.all? { |word| word.length.between?(3, 8) }
        return false if (words & SEED_STOPWORDS).any? || words.uniq.size < words.size * 0.7

        words.join(" ")
      end

      def base58check(value)
        number = 0
        value.each_char do |char|
          index = BASE58.index(char)
          return nil unless index

          number = number * 58 + index
        end
        hex = number.to_s(16)
        hex = "0#{hex}" if hex.length.odd?
        bytes = ("\x00".b * value[/\A1*/].length) + [hex].pack("H*")
        return nil if bytes.bytesize < 5

        body = bytes.byteslice(0, bytes.bytesize - 4)
        Digest::SHA256.digest(Digest::SHA256.digest(body)).byteslice(0, 4) == bytes.byteslice(-4, 4) ? body : nil
      end

      def wif(value, _match, _line)
        body = base58check(value)
        !body.nil? && body.getbyte(0) == 0x80 && [33, 34].include?(body.bytesize)
      end

      def marking(value, _match, line)
        stripped = line.strip
        return false if stripped.length > 90
        return true if value == value.upcase

        stripped.start_with?("#") && value.match?(/\A[A-Z]/) && stripped.sub(/\A#+\s*/, "") == value
      end

      def person_phrase(value, _match, _line)
        !placeholder?(value)
      end

      def icd(value, match, _line)
        return false if value.match?(/\A[A-Z]00\z/)

        value.include?(".") || !capture(match, :label).to_s.match?(/\Adx\z/i)
      end
    end
  end
end
