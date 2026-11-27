# scripts/relocation_names.cr
require "http/client"
require "json"
require "uri"

OUTPUT = "src/llvmm/object/relocation_names.cr"
GITHUB = URI.parse("https://api.github.com")
RAW    = "https://raw.githubusercontent.com/llvm/llvm-project"

ELF_TABLES = {
  "ELF_X86_64"  => "x86_64",
  "ELF_I386"    => "i386",
  "ELF_AARCH64" => "AArch64",
  "ELF_ARM"     => "ARM",
  "ELF_RISCV"   => "RISCV",
}

COFF_TABLES = {
  "COFF_AMD64" => "x86_64",
  "COFF_ARM64" => "aarch64",
}

MACHO_TABLES = {
  "MACHO_X86_64" => "x86_64",
  "MACHO_ARM64"  => "aarch64",
}

TEMPLATE = <<-CRYSTAL
  # src/llvmm/object/relocation_names.cr
  class LLVMM::ObjectFile
    private module RelocationNames
      UNKNOWN = "Unknown"

      def self.for(header : Bytes) : Hash(UInt64, String)?
        elf(header) || macho(header) || coff(header)
      end

      private def self.elf(header : Bytes) : Hash(UInt64, String)?
        return unless header.size >= 20 && header[0] == 0x7f_u8 && header[1] == 'E'.ord && header[2] == 'L'.ord && header[3] == 'F'.ord
        machine = header[5] == 2_u8 ? (header[18].to_u16 << 8) | header[19] : header[18].to_u16 | (header[19].to_u16 << 8)
        case machine
        when 62   then ELF_X86_64
        when 3, 6 then ELF_I386
        when 183  then ELF_AARCH64
        when 40   then ELF_ARM
        when 243  then ELF_RISCV
        end
      end

      private def self.macho(header : Bytes) : Hash(UInt64, String)?
        return unless header.size >= 8 && header[0] == 0xcf_u8 && header[1] == 0xfa_u8 && header[2] == 0xed_u8 && header[3] == 0xfe_u8
        case IO::ByteFormat::LittleEndian.decode(UInt32, header[4, 4])
        when 0x01000007             then MACHO_X86_64
        when 0x0100000c, 0x0200000c then MACHO_ARM64
        end
      end

      private def self.coff(header : Bytes) : Hash(UInt64, String)?
        return unless header.size >= 20
        case IO::ByteFormat::LittleEndian.decode(UInt16, header[0, 2])
        when 0x8664                 then COFF_AMD64
        when 0xaa64, 0xa641, 0xa64e then COFF_ARM64
        end
      end

  %{tables}
    end
  end

  CRYSTAL

def raw_base : String
  if proxy = ENV["GH_PROXY"]?
    "#{proxy}/#{RAW}"
  else
    RAW
  end
end

def http_get(uri : URI) : String
  headers  = HTTP::Headers{"User-Agent" => "llvmm-relocation_names"}
  response = HTTP::Client.get(uri, headers: headers)
  raise "GET #{uri} -> #{response.status_code}" unless response.success?
  response.body
end

def fetch(tag : String, path : String) : String
  http_get(URI.parse("#{raw_base}/#{tag}/llvm/#{path}"))
end

def parse_int(literal : String) : UInt64
  literal.to_u64(prefix: true)
end

def slice_between(source : String, start : String, finish : String, what : String) : String
  from = source.index(start) || raise "#{what}: '#{start}' not found"
  to = source.index(finish, from) || raise "#{what}: '#{finish}' not found after '#{start}'"
  source[from...to]
end

def elf_table(tag : String, file : String) : Hash(UInt64, String)
  table = {} of UInt64 => String
  fetch(tag, "include/llvm/BinaryFormat/ELFRelocs/#{file}.def").each_line do |line|
    next if line.lstrip.starts_with?("//")
    if match = line.match(/\A\s*ELF_RELOC\(\s*(\w+)\s*,\s*(0x[0-9a-fA-F]+|\d+)\s*\)/)
      table.put_if_absent(parse_int(match[2])) { match[1] }
    end
  end
  table
end

def coff_table(header : String, source : String, arch : String) : Hash(UInt64, String)
  function = source[(source.index("StringRef COFFObjectFile::getRelocationTypeName") || raise "COFF: getRelocationTypeName not found")..]
  body = slice_between(function, "case Triple::#{arch}:", "default:", "COFF #{arch}")
  table = {} of UInt64 => String
  body.scan(/LLVM_COFF_SWITCH_RELOC_TYPE_NAME\((\w+)\)/) do |match|
    name = match[1]
    value = header.match(/\b#{name}\s*=\s*(0x[0-9a-fA-F]+|\d+)/) || raise "COFF: value of #{name} not found in COFF.h"
    table.put_if_absent(parse_int(value[1])) { name }
  end
  table
end

def macho_table(source : String, arch : String) : Hash(UInt64, String)
  function = source[(source.index("void MachOObjectFile::getRelocationTypeName") || raise "Mach-O: getRelocationTypeName not found")..]
  case_body = function[(function.index("case Triple::#{arch}:") || raise "Mach-O #{arch}: case not found")..]
  body = slice_between(case_body, "Table[] =", "};", "Mach-O #{arch}")
  table = {} of UInt64 => String
  body.scan(/"(\w+)"/).each_with_index { |match, index| table[index.to_u64] = match[1] }
  table
end

def render(name : String, table : Hash(UInt64, String)) : String
  raise "#{name}: no relocations parsed" if table.empty?
  String.build do |io|
    io << "    " << name << " = {\n"
    table.keys.sort!.each { |type| io << "      0x" << type.to_s(16) << "_u64 => " << table[type].inspect << ",\n" }
    io << "    }\n"
  end
end

tag = ARGV[0]? || begin
  if ENV["GH_PROXY"]?
    STDERR.puts "GH_PROXY is set; pass the llvmorg tag explicitly (GitHub API is not proxied)"
    exit 1
  end
  release = JSON.parse(http_get(URI.parse("#{GITHUB}/repos/llvm/llvm-project/releases/latest")))
  release["tag_name"].as_s
end

unless tag.starts_with?("llvmorg-")
  STDERR.puts "Unexpected tag: #{tag}"
  exit 1
end

coff_header = fetch(tag, "include/llvm/BinaryFormat/COFF.h")
coff_source = fetch(tag, "lib/Object/COFFObjectFile.cpp")
macho_source = fetch(tag, "lib/Object/MachOObjectFile.cpp")

tables = [] of {String, Hash(UInt64, String)}
ELF_TABLES.each { |name, file| tables << {name, elf_table(tag, file)} }
COFF_TABLES.each { |name, arch| tables << {name, coff_table(coff_header, coff_source, arch)} }
MACHO_TABLES.each { |name, arch| tables << {name, macho_table(macho_source, arch)} }

File.write(OUTPUT, TEMPLATE.sub("%{tables}", tables.join("\n") { |(name, table)| render(name, table) }.rchop))
status = Process.run(ENV.fetch("CRYSTAL", "crystal"), ["tool", "format", OUTPUT], output: STDOUT, error: STDERR)
raise "crystal tool format #{OUTPUT} failed" unless status.success?
tables.each { |(name, table)| puts "#{name}: #{table.size}" }
puts "Wrote #{OUTPUT} from #{tag}"
