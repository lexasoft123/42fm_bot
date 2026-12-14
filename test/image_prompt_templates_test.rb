require_relative 'test_helper'
require_relative '../lib/image_gen'

class ImagePromptTemplatesTest < Minitest::Test
  ADAPTERS = [
    ImageGen::AtlasAdapter,
    ImageGen::FluxAdapter,
    ImageGen::CloseRouterImgAdapter,
  ].freeze

  def test_all_adapters_use_the_shared_template_with_comedy_on_request
    ADAPTERS.each do |klass|
      assert_same ImageGen::PromptTemplates::TEXT_TO_IMAGE,
                  klass.allocate.prompt_template(:text_to_image), klass.name
    end

    template = ImageGen::PromptTemplates::TEXT_TO_IMAGE
    assert_includes template, 'Если пользователь просит смешную, абсурдную или пародийную сцену'
    assert_includes template, 'один видимый гэг'
    assert_includes template, 'не навязывай юмор'
    assert_includes template, 'Длина — по необходимости'
    assert_includes template, 'служебные номера задач, статусы очереди и доставки'
    assert_includes template, 'дословные надписи — обязательные условия'
  end

  def test_all_adapters_use_the_shared_direct_edit_template
    ADAPTERS.each do |klass|
      assert_same ImageGen::PromptTemplates::EDIT,
                  klass.allocate.prompt_template(:edit), klass.name
    end

    template = ImageGen::PromptTemplates::EDIT
    assert_includes template, 'Для локальной правки опиши только запрошенные изменения на исходнике'
    assert_includes template, 'без перечисления'
    refute_includes template, '%{context}'
    refute_includes template, '%{knowledge}'
  end

  def test_edit_template_distinguishes_full_redraws_from_local_edits
    template = ImageGen::PromptTemplates::EDIT
    assert_includes template, 'Для полной перерисовки или нового варианта'
    assert_includes template, 'Опиши новую версию с заметными отличиями'
    assert_includes template, 'выбери уместное'
    assert_includes template, 'полной перерисовке команду оставить всё остальное без изменений'
  end

  def test_all_adapters_use_the_same_literal_text_edit_without_ambient_context
    ADAPTERS.each do |klass|
      assert_same ImageGen::PromptTemplates::EXACT_EDIT,
                  klass.allocate.prompt_template(:exact_edit), klass.name
    end

    template = ImageGen::PromptTemplates::EXACT_EDIT
    assert_includes template, 'в приложенном изображении'
    assert_includes template, 'Используй новую надпись дословно'
    assert_includes template, 'Измени только'
    assert_includes template, 'остальной текст'
    refute_includes template, '%{context}'
    refute_includes template, '%{knowledge}'
  end

  def test_adult_templates_forbid_inventing_minors
    assert_includes ImageGen::PromptTemplates::TEXT_TO_IMAGE, 'Не добавляй несовершеннолетних'
    assert_includes ImageGen::PromptTemplates::EDIT, 'Не добавляй несовершеннолетних'
  end
end
