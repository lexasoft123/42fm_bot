module Commands
  class TtsVoice < Base
    PATTERN = /^\s*(ублюдки\s+|бот[,]?\s*(скажи|зачитай)\s+)(?<voice>ганс)?\s*(минус)?\s*(?<track>\d+)?\s*((?<horoscope>гороскоп.*)|(?<text>.*))/im

    EXPLICIT = /
      \A(?:ублюдки\s+|бот,?\s+(?:(?<karaoke>зачитай)\s+|скажи:\s*|скажи\s+(?=ганс\s)))
      (?:(?<voice>ганс)\s+)?(?:минус\s+(?:(?<track>\d+)\s+)?)?
      (?:(?<horoscope>гороскоп)|(?<text>\S.*))\z
    /imx

    def match?
      cmd =~ pattern
    end

    def execute
      m = pattern.match(@ctx.harness? ? (message.text || message.caption) : cmd)
      voice_id = m[:voice]&.downcase == 'ганс' ? "Hans" : "Maxim"
      horoscope = m[:horoscope]
      text = m[:text].to_s.truncate(Settings.voice_messages["max_letters"])
      track = m[:track]
      minus = @ctx.harness? ? !!m[:karaoke] : !!(cmd =~ /зачитай/i)
      track_id = (minus && track) ? track.to_i : nil

      text = Horoscope.new(user.name).predict! if horoscope && !horoscope.empty?

      path = TtsService.speak(text, voice: voice_id, minus: minus, track_id: track_id)
      CommandResult.voice(path)
    rescue => e
      LOGGER.error "[chat=#{chat_id}] #{self.class.name} failed: #{e.message}"
      CommandResult.text('Не смог зачитать :(')
    end

    private

    def pattern
      @ctx.harness? ? EXPLICIT : PATTERN
    end
  end
end
