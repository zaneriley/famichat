defmodule FamichatWeb.TelemetryMetricsTest do
  use ExUnit.Case, async: true

  # Two dashboard metrics once listened for [:auth_tokens, ...], an event
  # nothing emits (the code emits [:famichat, :auth, :tokens, ...]), and two
  # others were the same metric under two names.

  @known_prefixes [:famichat, :phoenix, :vm]

  test "every metric listens to an event under a known prefix" do
    for metric <- FamichatWeb.Telemetry.metrics() do
      assert hd(metric.event_name) in @known_prefixes,
             "#{Enum.join(metric.name, ".")} listens to #{inspect(metric.event_name)}"
    end
  end

  test "no two metrics measure the same thing" do
    duplicates =
      FamichatWeb.Telemetry.metrics()
      |> Enum.frequencies_by(
        &{&1.__struct__, &1.event_name, &1.measurement, &1.tags}
      )
      |> Enum.filter(fn {_key, n} -> n > 1 end)

    assert duplicates == []
  end
end
