defmodule TravelingPoet.ChatReplyCleaningTest do
  use TravelingPoet.DataCase, async: false

  import TravelingPoet.Fixtures

  alias TravelingPoet.Chat

  @hello "Shari, I'm Magnus Quillon, your poet on the road."

  describe "clean_reply/1" do
    test "drops the poet's own narration before the divider (openings seen on prod)" do
      for opening <- [
            "Published! Now the final step, the hello.",
            "Done. Now the postcard.",
            "Your first page is live. And now, hello.",
            "Published. Let me check about_you: needs_draft is false, so no note to write. Time for the postcard.",
            "Published. Now the postcard, with the chat sign-off asking about next steps per scout.md.",
            "Already logged the Midosuji illumination as an event back in October, can't re-add it. The entry is published.\n\nPublished! Time for the postcard.",
            "Published! Now for the sign-off."
          ] do
        assert Chat.clean_reply("#{opening}\n\n---\n\n#{@hello}") == @hello
      end
    end

    test "leaves a conversational opening, a heading, and a divider deeper in the reply" do
      kept = [
        "No problem! Here's the last thing I shared:\n\n---\n\n#{@hello}",
        "Thank you! Kyoto is generous. Here's what I'd put on your list, by mood:\n\n---\n\n- Fushimi Inari",
        "**Day 2, published from Lisbon**\n\n---\n\n#{@hello}",
        "#{@hello}\n\nI published my first page.\n\n---\n\nMore soon.",
        "Published! Here it is.",
        "#{@hello}\n\nHere's my first postcard:\n\n---\n\nThe river at dawn.",
        "Published.\n\n---\n\n   "
      ]

      for reply <- kept, do: assert(Chat.clean_reply(reply) == reply)
    end

    test "a markdown table is not a divider" do
      reply = "Published. Here's the recap:\n| Step | Done |\n|---|---|\n| Page | yes |"
      assert Chat.clean_reply(reply) == reply
    end
  end

  describe "saving a reply" do
    test "the stored message is clean, and the second saver of the same reply finds it" do
      user = user_fixture()
      raw = "Published! Now the final step, the hello.\n\n---\n\n#{@hello}"

      # AgentSession saves first, on the system channel
      assert {:ok, %Chat.ChatMessage{content: @hello}} =
               Chat.create_agent_message_once(%{user_id: user.id, content: raw, channel: "system"})

      # an open chat panel streamed the same raw reply and saves it too
      assert {:ok, :duplicate} = Chat.create_agent_message_once(%{user_id: user.id, content: raw})
      assert %Chat.ChatMessage{content: @hello} = Chat.recent_agent_message(user.id, raw)
      assert [%{content: @hello}] = Chat.list_messages(user.id)
    end
  end
end
