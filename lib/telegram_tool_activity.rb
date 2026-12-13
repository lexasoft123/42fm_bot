# Public, turn-local labels for activity that the bot actually started.
# Tool inputs and outputs never enter the status shown in Telegram.
class TelegramToolActivity
  MAX_STEPS = 3
  LABELS = {
    'google_search' => ['🔎 Ищу в интернете…', 'Поиск в интернете'],
    'queue_web_search' => ['🔎 Ставлю поиск в очередь…', 'Веб-поиск'],
    'fetch_page' => ['🌐 Читаю страницу…', 'Чтение страницы'],
    'load_messages' => ['📖 Читаю историю чата…', 'История чата'],
    'knowledge_search' => ['📚 Ищу сохранённые факты…', 'Поиск сохранённых фактов'],
    'hindsight_recall' => ['🧠 Готовлю поиск по памяти чата…', 'Поиск по памяти чата'],
    'hindsight_reflect' => ['🧠 Готовлю проверку фактов чата…', 'Проверка фактов чата'],
    'weather' => ['🌤 Проверяю погоду…', 'Погода'],
    'radio_current_track' => ['📻 Проверяю, что играет…', 'Текущий трек'],
    'radio_search' => ['🎧 Ищу трек…', 'Поиск музыки'],
    'radio_history' => ['📻 Смотрю историю эфира…', 'История эфира'],
    'radio_queue' => ['📻 Проверяю очередь эфира…', 'Очередь эфира'],
    'radio_request' => ['🎧 Заказываю трек…', 'Заказ трека'],
    'view_image' => ['🔍 Рассматриваю изображение…', 'Просмотр изображения'],
    'generate_image' => ['🖼 Готовлю запрос на изображение…', 'Создание изображения'],
    'compose_song' => ['🎵 Готовлю запрос на песню…', 'Создание песни'],
    'cover_audio' => ['🎵 Готовлю запрос на кавер…', 'Создание кавера'],
    'cover_art' => ['🎨 Готовлю запрос на обложку…', 'Создание обложки'],
    'add_vocals' => ['🎤 Готовлю запрос на вокал…', 'Добавление вокала'],
    'separate_vocals' => ['🎙 Готовлю разделение аудио…', 'Разделение аудио'],
    'convert_to_wav' => ['🎧 Готовлю запрос на WAV…', 'Экспорт в WAV'],
    'task_status' => ['⏳ Проверяю статус задачи…', 'Статус задачи'],
    'cancel_task' => ['⏹ Отменяю задачу…', 'Отмена задачи']
  }.freeze
  DEFAULT_LABEL = ['⚙ Выполняю действие…', 'Действие'].freeze
  OUTCOMES = {
    finished: ['•', nil], done: ['✓', nil], failed: ['⚠', 'ошибка'],
    queued: ['⏳', 'в очереди'], deferred: ['⏸', 'отложено'], cancelled: ['◼', 'отменено']
  }.freeze

  Status = Data.define(:headline, :steps) do
    def text
      ([headline] + steps).join("\n")
    end
  end

  def initialize(thinking_text:)
    @thinking_text = thinking_text
    @steps = []
    @active = {}
    @lock = Mutex.new
  end

  def start(name, id: name)
    @lock.synchronize { @active[id] = LABELS.fetch(name, DEFAULT_LABEL).first }
  end

  def finish(name, outcome:, id: name)
    marker, detail = OUTCOMES.fetch(outcome)
    label = LABELS.fetch(name, DEFAULT_LABEL).last
    line = "#{marker} #{label}"
    line += " · #{detail}" if detail

    @lock.synchronize do
      @active.delete(id)
      if @steps.last&.first == line
        @steps.last[1] += 1
      else
        @steps << [line, 1]
        @steps.shift if @steps.length > MAX_STEPS
      end
    end
  end

  def status
    @lock.synchronize do
      headline = @active.values.last || (@steps.empty? ? @thinking_text : '✍ Готовлю ответ…')
      lines = @steps.map { |line, count| count == 1 ? line : "#{line} ×#{count}" }
      Status.new(headline, lines)
    end
  end
end
