defmodule Ixway.SavedViewsTest do
  @moduledoc """
  Saved views (ADR-0217): a page id and its canonical params, owned by their
  author. Views are personal only, so to anyone but the author a view does
  not exist.
  """

  use Ixway.DataCase, async: true

  import Ixway.AccountsFixtures

  alias Ixway.SavedViews
  alias Ixway.SavedViews.SavedView

  @params %{"window" => "month", "model" => "~opus"}

  setup do
    %{author: user_fixture(), other: user_fixture()}
  end

  describe "the author" do
    test "saves, lists, opens, renames, updates and deletes", %{author: author} do
      assert {:ok, %SavedView{} = view} = SavedViews.save(author, "spend", "Opus spend", @params)
      assert view.visibility == :personal
      assert view.owner_id == author.id

      assert [%{id: id}] = SavedViews.list(author)
      assert id == view.id
      assert [%{id: ^id}] = SavedViews.list_for_page(author, "spend")
      assert SavedViews.list_for_page(author, "sessions") == []
      assert %SavedView{params: @params} = SavedViews.get(author, view.id)

      assert {:ok, %{name: "Opus chat spend"}} =
               SavedViews.update(author, view.id, %{name: "  Opus chat spend "})

      assert {:ok, %{params: %{"window" => "week"}, page: "spend"}} =
               SavedViews.update(author, view.id, %{
                 params: %{"window" => "week"},
                 page: "sessions"
               })

      assert :ok = SavedViews.delete(author, view.id)
      assert SavedViews.get(author, view.id) == nil
      assert SavedViews.list(author) == []
    end

    test "lists their views by name", %{author: author} do
      {:ok, _} = SavedViews.save(author, "spend", "b", %{})
      {:ok, _} = SavedViews.save(author, "sessions", "a", %{})

      assert Enum.map(SavedViews.list(author), & &1.name) == ["a", "b"]
    end

    test "cannot reuse a name", %{author: author} do
      {:ok, _} = SavedViews.save(author, "spend", "Mine", %{})

      assert {:error, %Ecto.Changeset{} = changeset} =
               SavedViews.save(author, "waste", "Mine", %{})

      assert %{name: [_]} = errors_on(changeset)
    end
  end

  describe "anyone else" do
    setup %{author: author} do
      {:ok, view} = SavedViews.save(author, "spend", "Opus spend", @params)
      %{view: view}
    end

    test "never lists or opens the view", %{other: other, view: view} do
      assert SavedViews.list(other) == []
      assert SavedViews.list_for_page(other, "spend") == []
      assert SavedViews.get(other, view.id) == nil
    end

    test "cannot rename, update or delete it", %{author: author, other: other, view: view} do
      assert {:error, :not_found} = SavedViews.update(other, view.id, %{name: "Mine now"})
      assert {:error, :not_found} = SavedViews.update(other, view.id, %{params: %{}})
      assert {:error, :not_found} = SavedViews.delete(other, view.id)

      assert %{name: "Opus spend", params: @params} = SavedViews.get(author, view.id)
    end

    test "a caller with no account, or a suspended author, owns nothing", %{
      author: author,
      view: view
    } do
      assert SavedViews.list(nil) == []
      assert SavedViews.get("not-a-uuid", view.id) == nil
      assert {:error, :forbidden} = SavedViews.save(nil, "spend", "x", %{})

      author |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
      assert SavedViews.list(author.id) == []
      assert {:error, :forbidden} = SavedViews.delete(author.id, view.id)
    end
  end

  describe "what is refused" do
    test "a page id that is not a nav id", %{author: author} do
      assert {:error, %Ecto.Changeset{} = changeset} =
               SavedViews.save(author, "/spend?x=1", "Bad", %{})

      assert %{page: [_]} = errors_on(changeset)
    end

    test "params outside the codec's shape", %{author: author} do
      for params <- [%{"window" => 7}, %{"not" => %{"class" => %{"x" => "y"}}}, %{"a" => [1]}, []] do
        assert {:error, :invalid_params} = SavedViews.save(author, "spend", "Bad", params)
      end

      assert {:ok, _} =
               SavedViews.save(author, "sessions", "Good", %{
                 "backend" => ["a", "b"],
                 "not" => %{"class" => "", "status" => ["ok"]}
               })
    end

    test "params past 2,048 bytes", %{author: author} do
      assert {:error, :params_too_large} =
               SavedViews.save(author, "spend", "Long", %{"model" => String.duplicate("a", 2_100)})
    end

    test "a credential in the name or the params", %{author: author} do
      key = "sk-ant-api03-" <> String.duplicate("a", 40)

      assert {:error, :credential_in_view} =
               SavedViews.save(author, "spend", "x", %{"model" => key})

      assert {:error, :credential_in_view} = SavedViews.save(author, "spend", key, %{})
    end
  end
end
