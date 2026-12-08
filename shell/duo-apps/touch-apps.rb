#!/usr/bin/env ruby
# List AppStream apps that support touch and a display of at most 420 px.

require "date"
require "psych"
require "rexml/document"
require "zlib"

MAX_DISPLAY_LENGTH = 420
APP_TYPES = %w[desktop-application web-application].freeze
RELATIONS = %w[requires recommends supports].freeze

def small_display?(relation, value)
  return true if %w[small xsmall].include?(value.to_s.strip)

  pixels = Integer(value.to_s, 10, exception: false)
  pixels && [nil, "", "le", "lt"].include?(relation) && pixels <= MAX_DISPLAY_LENGTH
end

def dep11_rows(input)
  Psych.safe_load_stream(input, permitted_classes: [Date, Time]).filter_map do |entry|
    next unless entry.is_a?(Hash) && APP_TYPES.include?(entry["Type"])

    relations = RELATIONS.flat_map { |relation| entry[relation.capitalize] || [] }
    next unless relations.any? { |item| item["control"] == "touch" }

    small = relations.any? do |item|
      display = item["display_length"]
      if display.is_a?(Hash)
        small_display?(display.fetch("compare", "le"), display.fetch("value", display["px"]))
      else
        small_display?("le", display)
      end
    end
    next unless small

    [entry.fetch("ID"), entry.fetch("Package", ""), entry.dig("Name", "C") || ""]
  end
end

def xml_rows(input)
  document = REXML::Document.new(input)
  REXML::XPath.match(document, "//component").filter_map do |entry|
    type = entry.attributes["type"]
    next unless APP_TYPES.include?(type) || type == "desktop"

    relations = RELATIONS.flat_map { |relation| entry.get_elements(relation) }
    controls = relations.flat_map { |section| section.get_elements("control") }
    next unless controls.any? { |control| control.text.to_s.strip == "touch" }

    displays = relations.flat_map { |section| section.get_elements("display_length") }
    next unless displays.any? { |display| small_display?(display.attributes["compare"], display.text) }

    %w[id bundle name].map { |element| entry.elements[element]&.text.to_s }
  end
end

abort "usage: #{File.basename($PROGRAM_NAME)} CATALOG.yml.gz|CATALOG.xml[.gz]" unless ARGV.length == 1

path = ARGV.first
reader = path.end_with?(".gz") ? Zlib::GzipReader : File
begin
  reader.open(path) do |input|
    rows = path.end_with?(".yml.gz", ".yaml.gz", ".yml", ".yaml") ? dep11_rows(input) : xml_rows(input)
    rows.uniq.sort.each { |row| puts row.join("\t") }
  end
rescue Psych::Exception, REXML::ParseException, Zlib::Error, SystemCallError => error
  abort "#{path}: #{error.message}"
end
