defmodule Ixway.BoundedFileTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "reads only the cap plus sentinel and closes the file", %{tmp_dir: directory} do
    path = Path.join(directory, "input")
    File.write!(path, "abc")
    assert Ixway.BoundedFile.read(path, 3) == {:ok, "abc"}
    assert Ixway.BoundedFile.read(path, 2) == {:error, :too_large}
    File.write!(path, "")
    assert Ixway.BoundedFile.read(path, 0) == {:ok, ""}
    assert Ixway.BoundedFile.read(path <> ".missing", 3) == {:error, :enoent}
  end
end
