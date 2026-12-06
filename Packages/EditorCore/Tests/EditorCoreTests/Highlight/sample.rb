# Comment
require "json"

module Editor
  class Document < Base
    attr_reader :path
    MAX = 100

    def initialize(path, mode: :read)
      @path = path
      @@count = 0
    end

    def open
      text = File.read(@path)
      puts "Read #{text.size} chars", 3.5, true, nil
      text =~ /\d+/ ? self : nil
    end
  end
end
