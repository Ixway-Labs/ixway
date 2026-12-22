defmodule Ixway.Repo.Migrations.AddImageDimensions do
  use Ecto.Migration

  # Sniffed from the base64 payload at settlement — PNG, JPEG and GIF headers
  # only, bytes already in hand — so the image formula
  # (⌈w/28⌉ × ⌈h/28⌉ patches) can pin image blocks exactly instead of
  # falling back to a character-length estimate over base64 text, the
  # fallback that leaves an "exact" image method almost never firing.
  # Identity-tier metadata: written whether or not content is retained, and
  # untouched by retention sweeps.
  def change do
    alter table(:content_blocks) do
      add :image_w, :integer
      add :image_h, :integer
    end
  end
end
