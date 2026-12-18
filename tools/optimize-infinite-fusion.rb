#!/usr/bin/env ruby
# frozen_string_literal: true

# Optional host-side startup optimizer for Pokémon Infinite Fusion (1 & 2)
# running under mkxp-z on low-power handhelds such as the R36S (RK3326).
#
# This script contains NO game data and NO hardcoded keys: if the game's
# scripts use XOR obfuscation on Data/*.dat, the key is read dynamically from
# the user's own Data/Scripts/001_Technical/000_Encryption.rb.
#
# What it optimizes (each step is skipped automatically if not applicable):
#   1. Data/messages.dat:
#      - Compacts huge sparse Array sections (e.g. Species/Kinds/Entries/
#        FormNames padded to 1,000,034 entries for triple-fusion IDs
#        1000001..1000033, ~3.99M empty strings) into sparse Hashes.
#      - Pre-decrypts XOR-obfuscated Marshal data into plain Marshal and
#        patches 003_Intl_Messages.rb to detect plain Marshal (0x04 0x08) and
#        avoid loading Data/messages.dat a second time in @@messagesFallback.
#   2. Data/*.dat (GameData):
#      - Pre-decrypts XOR-obfuscated Marshal .dat files into plain Marshal,
#        adds a 0x04 0x08 header check to 001_GameData.rb, and replaces the
#        byte-by-byte Ruby XOR loop in 000_Encryption.rb with chunked 32-bit
#        word blocks.
#   3. Data/sprites/CUSTOM_SPRITES & BASE_SPRITES:
#      - Precompiles the 232k-line text indexes into binary Marshal caches
#        (.rxdata) and patches 001_StartGame.rb to load them when up to date
#        (also replacing File.exists? with File.exist?).
#   4. Data/PkmnAnimations.rxdata (~12 MB):
#      - Defers the eager pbLoadBattleAnimations call in Game.initialize
#        (it is already lazy-loaded automatically on first battle/contest).
#   5. Intro cinematic (IntroScreen.rb & Movie.rb):
#      - Fixes Windows backslashes in the intro frame path for Linux, fixes
#        the ~300 MB RPG::Cache frame leak in Movie#playInViewPort (and makes
#        button-skipping responsive), and makes the intro video toggleable via
#        an optional skip-intro.txt flag file (pass --skip-intro to create it).
#
# Usage:
#   ruby tools/optimize-infinite-fusion.rb [--dry-run] [--no-backup] [--skip-intro] <game_dir>

require "fileutils"
require "optparse"

# Minimal stub matching Pokemon Essentials' OrderedHash Marshal wire format
# so Data/messages.dat can be round-tripped faithfully outside the game engine.
class OrderedHash < Hash
  def initialize
    @keys = []
    super
  end

  def []=(key, value)
    oldvalue = self[key]
    if !oldvalue && value
      @keys.push(key)
    elsif !value
      @keys |= []
      @keys -= [key]
    end
    super(key, value)
  end

  def self._load(string)
    ret = new
    keys, values = Marshal.load(string)
    keys.each_with_index { |k, i| ret[k] = values[i] }
    ret
  end

  def _dump(_depth = 100)
    values = @keys.map { |k| self[k] }
    Marshal.dump([@keys, values])
  end
end

SPARSE_ARRAY_THRESHOLD = 10_000
VALID_MARSHAL_TYPES = ["{", "[", "o", "c", "u", "I", '"', ":", "i", "0", "T", "F", "f", "l", "/", "S", "U", "C", "e"].freeze

options = { dry_run: false, backup: true, skip_intro: false }
parser = OptionParser.new do |opts|
  opts.banner = "Usage: ruby #{$PROGRAM_NAME} [options] <game_dir>"
  opts.on("--dry-run", "Inspect and report changes without writing files") { options[:dry_run] = true }
  opts.on("--no-backup", "Do not create .bak copies before modifying files") { options[:backup] = false }
  opts.on("--skip-intro", "Also create skip-intro.txt to skip the intro video on boot") { options[:skip_intro] = true }
  opts.on("-h", "--help", "Show this help") do
    puts opts
    exit 0
  end
end
parser.parse!(ARGV)

if ARGV.length != 1
  warn parser.banner
  exit 1
end

game_dir = File.expand_path(ARGV[0])
data_dir = File.join(game_dir, "Data")
scripts_dir = File.join(data_dir, "Scripts")

unless Dir.exist?(data_dir) && Dir.exist?(scripts_dir)
  warn "Error: #{game_dir} does not look like an RPG Maker / Infinite Fusion folder (missing Data/ or Data/Scripts/)."
  exit 1
end

def human_size(bytes)
  return "#{bytes} B" if bytes < 1024
  return format("%.1f KB", bytes / 1024.0) if bytes < 1024 * 1024
  format("%.2f MB", bytes / (1024.0 * 1024.0))
end

def marshal_header?(bytes)
  bytes.bytesize >= 3 &&
    bytes.getbyte(0) == 4 &&
    bytes.getbyte(1) == 8 &&
    VALID_MARSHAL_TYPES.include?(bytes.getbyte(2).chr)
end

def xor_bytes(data, key)
  len = data.bytesize
  return "".b if len == 0

  if key.length == 16
    k0, k1, k2, k3 = key.pack("C*").unpack("L<4")
    out = String.new(capacity: len, encoding: Encoding::BINARY)
    chunk = 262_144
    offset = 0
    while offset + 16 <= len
      n = len - offset
      n = chunk if n > chunk
      n = (n / 16) * 16
      words = data.byteslice(offset, n).unpack("L<*")
      i = 0
      wlen = words.length
      while i < wlen
        words[i]     ^= k0
        words[i + 1] ^= k1
        words[i + 2] ^= k2
        words[i + 3] ^= k3
        i += 4
      end
      out << words.pack("L<*")
      offset += n
    end
    if offset < len
      rem = data.byteslice(offset, len - offset).bytes
      rem.each_with_index { |b, j| rem[j] = b ^ key[j] }
      out << rem.pack("C*")
    end
    out
  else
    klen = key.length
    data.bytes.each_with_index.map { |b, i| b ^ key[i % klen] }.pack("C*")
  end
end

def write_with_backup(path, content, options)
  return if options[:dry_run]
  if options[:backup] && File.exist?(path)
    bak = "#{path}.bak"
    FileUtils.cp(path, bak) unless File.exist?(bak)
  end
  File.binwrite(path, content)
end

def read_xor_key(scripts_dir)
  enc_path = File.join(scripts_dir, "001_Technical", "000_Encryption.rb")
  return [nil, enc_path] unless File.exist?(enc_path)

  src = File.read(enc_path)
  if src =~ /ENCRYPTION_KEY\s*=\s*\[([^\]]+)\]/m
    nums = Regexp.last_match(1).scan(/0x[0-9a-fA-F]+|\d+/).map { |t| Integer(t) }
    return [nums, enc_path] unless nums.empty?
  end
  [nil, enc_path]
end

puts "Target: #{game_dir}#{options[:dry_run] ? ' (dry-run)' : ''}"

# ---------------------------------------------------------------------------
# 1. Detect XOR key and optimize 000_Encryption.rb
# ---------------------------------------------------------------------------
xor_key, enc_path = read_xor_key(scripts_dir)
if xor_key
  puts "[1/5] Detected #{xor_key.length}-byte XOR key in 000_Encryption.rb"
  if xor_key.length == 16
    src = File.read(enc_path)
    if src.include?("data.bytes.each_with_index.map")
      key_hex = xor_key.map { |b| format("0x%02X", b) }
      optimized_enc = <<~RUBY
        module Encryption
          ENCRYPTION_KEY = [#{key_hex[0, 8].join(', ')},
                            #{key_hex[8, 8].join(', ')}]
          KEY_U32 = ENCRYPTION_KEY.pack("C*").unpack("L<4").freeze
          CHUNK_BYTES = 262_144

          def self.xor(data)
            len = data.bytesize
            return "".b if len == 0

            out = String.new(capacity: len, encoding: Encoding::BINARY)
            k0, k1, k2, k3 = KEY_U32
            offset = 0
            while offset + 16 <= len
              n = len - offset
              n = CHUNK_BYTES if n > CHUNK_BYTES
              n = (n / 16) * 16
              words = data.byteslice(offset, n).unpack("L<*")
              i = 0
              wlen = words.length
              while i < wlen
                words[i]     ^= k0
                words[i + 1] ^= k1
                words[i + 2] ^= k2
                words[i + 3] ^= k3
                i += 4
              end
              out << words.pack("L<*")
              offset += n
            end
            if offset < len
              rem = data.byteslice(offset, len - offset).bytes
              rem.each_with_index { |b, j| rem[j] = b ^ ENCRYPTION_KEY[j] }
              out << rem.pack("C*")
            end
            out
          end
        end
      RUBY
      write_with_backup(enc_path, optimized_enc, options)
      puts "  - Optimized Encryption.xor in 000_Encryption.rb (chunked 32-bit blocks)"
    else
      puts "  - 000_Encryption.rb already optimized"
    end
  end
else
  puts "[1/5] No 000_Encryption.rb XOR key found (assuming plain Marshal .dat files)"
end

# ---------------------------------------------------------------------------
# 2. Compact & pre-decrypt Data/messages.dat + patch 003_Intl_Messages.rb
# ---------------------------------------------------------------------------
puts "[2/5] Checking Data/messages.dat..."
messages_path = File.join(data_dir, "messages.dat")
if File.exist?(messages_path)
  raw = File.binread(messages_path)
  was_encrypted = false
  if marshal_header?(raw)
    plain = raw
  elsif xor_key
    candidate = xor_bytes(raw, xor_key)
    if marshal_header?(candidate)
      plain = candidate
      was_encrypted = true
    else
      warn "  ! Skipping messages.dat: neither plain Marshal nor valid XOR payload"
      plain = nil
    end
  else
    warn "  ! Skipping messages.dat: unrecognized header"
    plain = nil
  end

  if plain
    msgs = Marshal.load(plain)
    compacted_sections = 0
    removed_empty = 0

    if msgs.is_a?(Array)
      (1...msgs.length).each do |sec_idx|
        sec = msgs[sec_idx]
        next unless sec.is_a?(Array) && sec.length >= SPARSE_ARRAY_THRESHOLD

        non_empty = {}
        sec.each_with_index do |val, idx|
          non_empty[idx] = val if val && !val.empty?
        end
        if non_empty.size * 10 < sec.length
          removed_empty += (sec.length - non_empty.size)
          msgs[sec_idx] = non_empty
          compacted_sections += 1
        end
      end
    end

    if compacted_sections > 0 || was_encrypted
      new_bytes = Marshal.dump(msgs)
      write_with_backup(messages_path, new_bytes, options)
      puts "  - messages.dat: #{human_size(raw.bytesize)} -> #{human_size(new_bytes.bytesize)} " \
           "(compacted #{compacted_sections} sparse sections, removed #{removed_empty} empty slots" \
           "#{was_encrypted ? ', pre-decrypted' : ''})"
    else
      puts "  - messages.dat already compact and plain Marshal (#{human_size(raw.bytesize)})"
    end
  end
else
  puts "  - Data/messages.dat not found, skipping"
end

intl_path = File.join(scripts_dir, "001_Technical", "003_Intl_Messages.rb")
if File.exist?(intl_path)
  src = File.read(intl_path)
  orig_src = src.dup
  eol = src.include?("\r\n") ? "\r\n" : "\n"

  # 2a. Plain Marshal header check in loadMessageFile before XOR
  if src.include?("Marshal.load(Encryption.xor(raw))") && !src.include?("raw.getbyte(0) == 4 && raw.getbyte(1) == 8")
    src.sub!(
      /raw = File\.open\(filename, "rb"\) \{ \|f\| f\.read \}\r?\n(\s*)begin\r?\n\s*@messages = Marshal\.load\(Encryption\.xor\(raw\)\)/,
      "raw = File.open(filename, \"rb\") { |f| f.read }#{eol}" \
      "\\1if raw.bytesize >= 2 && raw.getbyte(0) == 4 && raw.getbyte(1) == 8#{eol}" \
      "\\1  @messages = Marshal.load(raw)#{eol}" \
      "\\1else#{eol}" \
      "\\1  begin#{eol}" \
      "\\1    @messages = Marshal.load(Encryption.xor(raw))"
    )
    src.sub!(
      /(\s*)rescue TypeError, ArgumentError\r?\n\s*@messages = Marshal\.load\(raw\).*\r?\n\s*end/,
      "\\1  rescue TypeError, ArgumentError#{eol}" \
      "\\1    @messages = Marshal.load(raw)  # fallback for old unencrypted file#{eol}" \
      "\\1  end#{eol}" \
      "\\1end"
    )
  end

  # 2b. Sparse Hash support in Messages.writeObject (after OrderedHash branch)
  if !src.include?("elsif msgs.is_a?(Hash)")
    src.sub!(
      /(f\.write\(valkey \+ "\\r\\n"\)\r?\n\s*f\.write\(value \+ "\\r\\n"\)\r?\n\s*end\r?\n)(\s*end)/,
      "\\1    elsif msgs.is_a?(Hash)#{eol}" \
      "      f.write(\"[\#{secname}]\\r\\n\")#{eol}" \
      "      msgs.keys.sort.each do |j|#{eol}" \
      "        next if nil_or_empty?(msgs[j])#{eol}" \
      "        value = Messages.normalizeValue(msgs[j])#{eol}" \
      "        origValue = origMessages ? Messages.normalizeValue(origMessages.get(secname, j)) : Messages.normalizeValue(MessageTypes.get(secname, j))#{eol}" \
      "        f.write(\"\#{j}\\r\\n\")#{eol}" \
      "        f.write(origValue + \"\\r\\n\")#{eol}" \
      "        f.write(value + \"\\r\\n\")#{eol}" \
      "      end#{eol}" \
      "\\2"
    )
  end

  # 2c. Sparse Hash support in getCount
  if !src.include?("@messages[type].is_a?(Hash)")
    src.sub!(
      /(def getCount\(type\)\r?\n\s*delayedLoad\r?\n\s*return 0 if !@messages\r?\n\s*return 0 if !@messages\[type\]\r?\n)(\s*return @messages\[type\]\.length)/,
      "\\1    if @messages[type].is_a?(Hash) && !@messages[type].is_a?(OrderedHash)#{eol}" \
      "      return @messages[type].empty? ? 0 : (@messages[type].keys.max + 1)#{eol}" \
      "    end#{eol}\\2"
    )
  end

  # 2d. Share loaded Data/messages.dat with @@messagesFallback to avoid double load
  if !src.include?("@@messagesFallback.instance_variable_set(:@messages") && !src.include?("setLoadedMessages")
    src.sub!(
      /def self\.loadMessageFile\(filename\)\r?\n\s*@@messages\.loadMessageFile\(filename\)\r?\n\s*end/,
      "def self.loadMessageFile(filename)#{eol}" \
      "    ret = @@messages.loadMessageFile(filename)#{eol}" \
      "    if filename == \"Data/messages.dat\" && ret#{eol}" \
      "      @@messagesFallback.instance_variable_set(:@messages, ret)#{eol}" \
      "      @@messagesFallback.instance_variable_set(:@filename, nil)#{eol}" \
      "    end#{eol}" \
      "    return ret#{eol}" \
      "  end"
    )
  end

  if src != orig_src
    write_with_backup(intl_path, src, options)
    puts "  - Patched 003_Intl_Messages.rb (plain Marshal fast-path, sparse Hash, shared fallback)"
  else
    puts "  - 003_Intl_Messages.rb already up to date"
  end
end

# ---------------------------------------------------------------------------
# 3. Pre-decrypt other XOR GameData .dat files + patch 001_GameData.rb
# ---------------------------------------------------------------------------
puts "[3/5] Checking Data/*.dat GameData files..."
if xor_key
  decrypted_count = 0
  decrypted_bytes = 0
  Dir.glob(File.join(data_dir, "*.dat")).sort.each do |dat_path|
    next if File.basename(dat_path) == "messages.dat"
    raw = File.binread(dat_path)
    next if marshal_header?(raw)
    candidate = xor_bytes(raw, xor_key)
    next unless marshal_header?(candidate)

    write_with_backup(dat_path, candidate, options)
    decrypted_count += 1
    decrypted_bytes += candidate.bytesize
  end
  puts "  - Pre-decrypted #{decrypted_count} GameData .dat files (#{human_size(decrypted_bytes)})"

  gamedata_path = File.join(scripts_dir, "010_Data", "001_GameData.rb")
  if File.exist?(gamedata_path)
    src = File.read(gamedata_path)
    orig_src = src.dup
    eol = src.include?("\r\n") ? "\r\n" : "\n"
    if src.include?("Encryption.xor(raw)") && !src.include?("raw.getbyte(0) == 4 && raw.getbyte(1) == 8")
      src.gsub!(
        /(\s*)raw = File\.open\(filename, "rb"\) \{ \|f\| f\.read \}\r?\n\1begin\r?\n\1  const_set\(:DATA, Marshal\.load\(Encryption\.xor\(raw\)\)\)/,
        "\\1raw = File.open(filename, \"rb\") { |f| f.read }#{eol}" \
        "\\1if raw.bytesize >= 2 && raw.getbyte(0) == 4 && raw.getbyte(1) == 8#{eol}" \
        "\\1  const_set(:DATA, Marshal.load(raw))#{eol}" \
        "\\1  return#{eol}" \
        "\\1end#{eol}" \
        "\\1begin#{eol}" \
        "\\1  const_set(:DATA, Marshal.load(Encryption.xor(raw)))"
      )
    end
    if src != orig_src
      write_with_backup(gamedata_path, src, options)
      puts "  - Patched 001_GameData.rb (plain Marshal 0x04 0x08 fast-path)"
    else
      puts "  - 001_GameData.rb already up to date"
    end
  end
else
  puts "  - Skipped (no XOR encryption detected)"
end

# ---------------------------------------------------------------------------
# 4. Precompile CUSTOM_SPRITES / BASE_SPRITES + defer pbLoadBattleAnimations
# ---------------------------------------------------------------------------
puts "[4/5] Checking sprite list caches and 001_StartGame.rb..."
sprites_dir = File.join(data_dir, "sprites")

custom_txt = File.join(sprites_dir, "CUSTOM_SPRITES")
if File.exist?(custom_txt)
  idx = {}
  File.foreach(custom_txt) do |line|
    filename = line.strip
    next unless filename =~ /^(\d+)\.(\d+)([a-zA-Z]*)\.png$/
    key = :"B#{$2.to_i}H#{$1.to_i}"
    (idx[key] ||= []) << ($3.empty? ? "" : $3)
  end
  dump = Marshal.dump(idx)
  write_with_backup("#{custom_txt}.rxdata", dump, options)
  puts "  - Built CUSTOM_SPRITES.rxdata (#{idx.size} keys, #{human_size(dump.bytesize)})"
end

base_txt = File.join(sprites_dir, "BASE_SPRITES")
if File.exist?(base_txt)
  idx = {}
  File.foreach(base_txt) do |line|
    filename = line.strip
    next unless filename =~ /^(\d+)([a-zA-Z]*)\.png$/
    key = $1.to_i
    (idx[key] ||= []) << ($2.empty? ? "" : $2)
  end
  dump = Marshal.dump(idx)
  write_with_backup("#{base_txt}.rxdata", dump, options)
  puts "  - Built BASE_SPRITES.rxdata (#{idx.size} keys, #{human_size(dump.bytesize)})"
end

start_game_path = File.join(scripts_dir, "003_Game processing", "001_StartGame.rb")
if File.exist?(start_game_path)
  src = File.read(start_game_path)
  orig_src = src.dup
  eol = src.include?("\r\n") ? "\r\n" : "\n"

  # 4a. Defer eager pbLoadBattleAnimations (already lazy-loaded on first battle/contest)
  src.sub!(
    /^(\s*)pbLoadBattleAnimations\r?$/,
    "\\1# Deferred: Data/PkmnAnimations.rxdata (~12 MB) is lazy-loaded on first battle/contest"
  )

  # 4b. Ruby 3.2+ File.exist? compatibility
  src.gsub!("File.exists?(Settings::CUSTOM_SPRITES_FILE_PATH)", "File.exist?(Settings::CUSTOM_SPRITES_FILE_PATH)")
  src.gsub!("File.exists?(Settings::BASE_SPRITES_FILE_PATH)", "File.exist?(Settings::BASE_SPRITES_FILE_PATH)")

  # 4c. Load prebuilt .rxdata caches when present and up to date
  if src.include?("def self.load_custom_sprites_list_cache") && !src.include?('CUSTOM_SPRITES_FILE_PATH + ".rxdata"') && !src.include?('txt_path}.rxdata')
    src.sub!(
      /(def self\.load_custom_sprites_list_cache\(\)\r?\n\s*return if !\$game_temp\.custom_sprites_list\.keys\.empty\?.*\r?\n)/,
      "\\1    cache_path = Settings::CUSTOM_SPRITES_FILE_PATH + \".rxdata\"#{eol}" \
      "    if File.exist?(cache_path) && File.mtime(cache_path) >= File.mtime(Settings::CUSTOM_SPRITES_FILE_PATH)#{eol}" \
      "      echoln \"loading prebuilt custom sprites cache\"#{eol}" \
      "      $game_temp.custom_sprites_list = load_data(cache_path)#{eol}" \
      "      echoln \"custom sprites loaded\"#{eol}" \
      "      return#{eol}" \
      "    end#{eol}"
    )
  end

  if src.include?("def self.load_base_sprites_list_cache") && !src.include?('BASE_SPRITES_FILE_PATH + ".rxdata"') && !src.include?('txt_path}.rxdata')
    src.sub!(
      /(def self\.load_base_sprites_list_cache\(\)\r?\n\s*return if !\$game_temp\.base_sprites_list\.keys\.empty\?.*\r?\n)/,
      "\\1    cache_path = Settings::BASE_SPRITES_FILE_PATH + \".rxdata\"#{eol}" \
      "    if File.exist?(cache_path) && File.mtime(cache_path) >= File.mtime(Settings::BASE_SPRITES_FILE_PATH)#{eol}" \
      "      echoln \"loading prebuilt base sprites cache\"#{eol}" \
      "      $game_temp.base_sprites_list = load_data(cache_path)#{eol}" \
      "      echoln \"base sprites loaded\"#{eol}" \
      "      return#{eol}" \
      "    end#{eol}"
    )
  end

  if src != orig_src
    write_with_backup(start_game_path, src, options)
    puts "  - Patched 001_StartGame.rb (prebuilt sprite caches, File.exist?, lazy battle animations)"
  else
    puts "  - 001_StartGame.rb already up to date"
  end
end

# ---------------------------------------------------------------------------
# 5. Intro cinematic: Linux path, Movie.rb RAM leak fix, optional skip-intro.txt
# ---------------------------------------------------------------------------
puts "[5/5] Checking intro cinematic scripts (IntroScreen.rb & Movie.rb)..."
intro_path = File.join(scripts_dir, "052_InfiniteFusion", "Menus", "IntroScreen.rb")
if File.exist?(intro_path)
  src = File.read(intro_path)
  orig_src = src.dup

  src.gsub!('"Graphics\\\\Pictures\\\\Intro\\\\INTRO-%03d"', '"Graphics/Pictures/Intro/INTRO-%03d"')
  unless src.include?('File.exist?("skip-intro.txt")')
    src.sub!(
      /^(\s*)playIntroCinematic(\s*)$/,
      "\\1playIntroCinematic unless File.exist?(\"skip-intro.txt\")\\2"
    )
  end

  if src != orig_src
    write_with_backup(intro_path, src, options)
    puts "  - Patched IntroScreen.rb (POSIX path + optional skip-intro.txt flag)"
  else
    puts "  - IntroScreen.rb already up to date"
  end
end

movie_path = File.join(scripts_dir, "052_InfiniteFusion", "Menus", "Movie.rb")
if File.exist?(movie_path)
  src = File.read(movie_path)
  orig_src = src.dup
  eol = src.include?("\r\n") ? "\r\n" : "\n"

  if src.include?("picture.bitmap = pbBitmap(frame)") && !src.include?("old_bmp.dispose")
    replacement = [
      "    picture = Sprite.new(viewport)",
      "    picture.visible = true",
      "    wait_frames = [Graphics.frame_rate / 20, 1].max",
      "    skipped = false",
      "    while (@currentFrame <= @maxFrame) && !skipped",
      "      frame = sprintf(@framesPath, @currentFrame)",
      "      old_bmp = picture.bitmap",
      "      resolved = pbResolveBitmap(frame)",
      "      picture.bitmap = resolved ? Bitmap.new(resolved) : nil",
      "      old_bmp.dispose if old_bmp && !old_bmp.disposed?",
      "      wait_frames.times do",
      "        Graphics.update",
      "        Input.update",
      "        if @canStopEarly && (Input.trigger?(Input::USE) || Input.trigger?(Input::ACTION) ||",
      "                             Input.trigger?(Input::BACK) || Input.trigger?(Input::SPECIAL))",
      "          skipped = true",
      "          break",
      "        end",
      "      end",
      "      @currentFrame += 1",
      "    end",
      "    picture.bitmap.dispose if picture.bitmap && !picture.bitmap.disposed?",
      "    picture.dispose"
    ].join(eol)

    src.sub!(
      /^[ \t]*while \(@currentFrame <= @maxFrame\).*?\r?\n[ \t]*break if Input\.trigger\?\(Input::C\) && @canStopEarly\r?\n[ \t]*frame = sprintf\(@framesPath, @currentFrame\)\r?\n[ \t]*picture = Sprite\.new\(viewport\)\r?\n[ \t]*picture\.bitmap = pbBitmap\(frame\)\r?\n[ \t]*picture\.visible\s*=\s*true\r?\n[ \t]*pbWait\(Graphics\.frame_rate \/ 20\)\r?\n[ \t]*picture\.dispose\r?\n[ \t]*@currentFrame \+= 1\r?\n[ \t]*end/,
      replacement
    )
  end

  if src != orig_src
    write_with_backup(movie_path, src, options)
    puts "  - Patched Movie.rb (dispose frames instead of leaking ~300 MB in RPG::Cache + responsive skip)"
  else
    puts "  - Movie.rb already up to date"
  end
end

skip_flag = File.join(game_dir, "skip-intro.txt")
if options[:skip_intro]
  if File.exist?(skip_flag)
    puts "  - skip-intro.txt already present"
  else
    File.binwrite(skip_flag, "") unless options[:dry_run]
    puts "  - Created skip-intro.txt (delete it anytime to re-enable the intro video)"
  end
else
  puts "  - Intro video kept enabled (create an empty skip-intro.txt or pass --skip-intro to skip it)"
end

puts "Done."
