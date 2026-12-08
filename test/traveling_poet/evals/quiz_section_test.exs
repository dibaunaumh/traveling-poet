defmodule TravelingPoet.Evals.Writing.QuizSectionTest do
  use ExUnit.Case, async: true

  alias TravelingPoet.Evals.Writing.QuizSection
  alias TravelingPoet.Quizzes.{Question, Quiz}

  @notes %{"high" => "Six for six.", "mid" => "Some stuck.", "low" => "That is why I write."}

  test "a stored quiz and a model's unchecked quiz read the same way" do
    stored = %Quiz{
      notes: @notes,
      questions: [
        %Question{
          position: 2,
          kind: "drawing",
          prompt: "Where was I?",
          options: [%{"id" => "a", "text" => "Zagora"}, %{"id" => "b", "text" => "Agdz"}],
          answer_id: "b",
          media_id: 7
        },
        %Question{
          position: 1,
          kind: "choice",
          prompt: "How many flowers?",
          options: [%{"id" => "a", "text" => "15,000"}, %{"id" => "b", "text" => "150,000"}],
          answer_id: "b",
          aside: "Picked before dawn."
        }
      ]
    }

    sent = %{
      "notes" => @notes,
      "questions" => [
        %{
          "kind" => "choice",
          "prompt" => "How many flowers?",
          "options" => [%{"text" => "15,000"}, %{"text" => "150,000", "source_key" => "k"}],
          "answer" => "b",
          "aside" => "Picked before dawn."
        },
        %{
          "kind" => "drawing",
          "prompt" => "Where was I?",
          "options" => ["Zagora", "Agdz"],
          "answer" => "b",
          "media_id" => 7
        }
      ]
    }

    assert %{"kind" => "quiz", "body" => body} = QuizSection.section(stored)
    assert QuizSection.section(sent)["body"] == body

    assert body =~ "**1. Which is true?** How many flowers?"
    assert body =~ "- a. 15,000\n- **b. 150,000** (right)"
    assert body =~ "*Then:* Picked before dawn."
    assert body =~ "**2. Where did I draw this?** Where was I?"
    assert body =~ "past drawings"
    assert body =~ "- *A low score:* That is why I write."
  end

  test "no quiz is no section" do
    assert QuizSection.section(nil) == nil
    assert QuizSection.section(%{"questions" => []}) == nil
  end
end
