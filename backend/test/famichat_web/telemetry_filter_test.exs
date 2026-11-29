defmodule FamichatWeb.TelemetryFilterTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias FamichatWeb.Telemetry

  @sensitive %{
    version_tag: "v1.0.0",
    encryption_flag: true,
    key_id: "KEY_TEST_v1",
    encryption_status: "enabled"
  }

  defp attach(event) do
    handler_id = "telemetry-filter-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:metadata, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp emit(event, metadata, opts) do
    attach(event)

    assert :ok =
             Telemetry.emit_event(
               event,
               System.monotonic_time(),
               metadata,
               opts
             )

    assert_receive {:metadata, emitted}
    emitted
  end

  describe "emit_event/4 with filter_sensitive_metadata: true" do
    test "drops sensitive fields with atom keys and keeps encryption_status on success" do
      emitted =
        emit(
          [:famichat, :test, :filter_atoms],
          Map.merge(@sensitive, %{status: :success, user_id: "u1"}),
          filter_sensitive_metadata: true
        )

      refute Map.has_key?(emitted, :version_tag)
      refute Map.has_key?(emitted, :encryption_flag)
      refute Map.has_key?(emitted, :key_id)
      assert emitted.encryption_status == "enabled"
      assert emitted.user_id == "u1"
    end

    test "drops sensitive fields with string keys" do
      emitted =
        emit(
          [:famichat, :test, :filter_strings],
          %{
            "version_tag" => "v1.0.0",
            "encryption_flag" => true,
            "key_id" => "KEY_TEST_v1",
            "user_id" => "u1"
          },
          filter_sensitive_metadata: true
        )

      assert Map.take(emitted, ["version_tag", "encryption_flag", "key_id"]) ==
               %{}

      assert emitted["user_id"] == "u1"
    end

    test "also drops encryption_status when the operation failed" do
      emitted =
        emit(
          [:famichat, :test, :filter_failure],
          @sensitive
          |> Map.put("encryption_status", "enabled")
          |> Map.put(:status, :error),
          filter_sensitive_metadata: true
        )

      refute Map.has_key?(emitted, :key_id)
      refute Map.has_key?(emitted, :encryption_status)
      refute Map.has_key?(emitted, "encryption_status")
      assert emitted.status == :error
    end

    test "does not write the sensitive values to the log" do
      Logger.put_module_level(Telemetry, :debug)
      on_exit(fn -> Logger.delete_module_level(Telemetry) end)

      log =
        capture_log([level: :debug], fn ->
          emit(
            [:famichat, :test, :filter_log],
            Map.put(@sensitive, :status, :success),
            filter_sensitive_metadata: true
          )
        end)

      assert log =~ "[:famichat, :test, :filter_log]"
      refute log =~ "KEY_TEST_v1"
      refute log =~ "v1.0.0"
    end
  end

  describe "emit_event/4 without the filter" do
    test "passes metadata through unchanged" do
      emitted =
        emit(
          [:famichat, :test, :no_filter],
          Map.put(@sensitive, :user_id, "u1"),
          []
        )

      assert emitted.key_id == "KEY_TEST_v1"
      assert emitted.version_tag == "v1.0.0"
    end
  end

  describe "with_telemetry/4 with filter_sensitive_metadata: true" do
    test "drops sensitive fields from the span metadata" do
      event = [:famichat, :test, :filter_span]
      attach(event ++ [:stop])

      assert :done =
               Telemetry.with_telemetry(
                 event,
                 @sensitive,
                 [filter_sensitive_metadata: true],
                 fn -> :done end
               )

      assert_receive {:metadata, emitted}
      refute Map.has_key?(emitted, :key_id)
      refute Map.has_key?(emitted, :version_tag)
      refute Map.has_key?(emitted, :encryption_flag)
    end
  end
end
