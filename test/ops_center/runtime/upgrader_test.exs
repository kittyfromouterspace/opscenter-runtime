defmodule OpsCenter.Runtime.UpgraderTest do
  use OpsCenter.Runtime.ConfigCase, async: false

  alias OpsCenter.Runtime.Upgrader

  test "status uses default marker location" do
    assert Upgrader.status().marker_path == "/var/lib/ops_center_runtime/pending_beams.tar.gz"
  end

  test "status accepts marker path overrides from options" do
    assert Upgrader.status(marker_dir: "/tmp/custom-marker", marker_file: "upgrade.tar.gz").marker_path ==
             "/tmp/custom-marker/upgrade.tar.gz"
  end

  test "status accepts marker path overrides from module config" do
    Application.put_env(:ops_center_runtime, Upgrader,
      marker_dir: "/tmp/module-marker",
      marker_file: "pending.tar.gz"
    )

    assert Upgrader.status().marker_path == "/tmp/module-marker/pending.tar.gz"
  end

  test "clear_marker uses configured marker path" do
    marker_dir = Path.join(System.tmp_dir!(), "ops-center-runtime-marker-#{System.unique_integer([:positive])}")
    marker_file = "pending.tar.gz"
    marker_path = Path.join(marker_dir, marker_file)

    on_exit(fn -> File.rm_rf(marker_dir) end)

    File.mkdir_p!(marker_dir)
    File.write!(marker_path, "marker")

    Application.put_env(:ops_center_runtime, Upgrader,
      marker_dir: marker_dir,
      marker_file: marker_file
    )

    assert Upgrader.clear_marker() == :ok
    refute File.exists?(marker_path)
  end
end
