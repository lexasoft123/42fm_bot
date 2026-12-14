CommandContext = Struct.new(
  :bot,
  :message,
  :user,
  :chat_id,
  :radio,
  :reply_master,
  :cmd,
  :bot_mention,
  keyword_init: true
)
