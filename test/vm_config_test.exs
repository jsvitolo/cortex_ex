defmodule CortexEx.VMConfigTest do
  use ExUnit.Case
  alias CortexEx.Diagnostics.{Cgroups, VMConfig}
  alias CortexEx.MCP.Tools

  @vm %{schedulers_online: 8, limits: %{}}
  @v2 %{
    "/proc/self/cgroup" => "0::/\n",
    "/proc/self/mountinfo" =>
      "224 223 0:32 / /sys/fs/cgroup ro,nosuid,nodev,noexec,relatime - cgroup2 cgroup rw,nsdelegate\n",
    "/sys/fs/cgroup/cpu.max" => "100000 100000\n",
    "/sys/fs/cgroup/cpu.stat" =>
      "usage_usec 10063\nnr_periods 0\nnr_throttled 0\nthrottled_usec 0\n",
    "/sys/fs/cgroup/memory.max" => "268435456\n",
    "/sys/fs/cgroup/memory.current" => "3108864\n",
    "/sys/fs/cgroup/memory.events" => "low 0\noom 0\noom_kill 0\n"
  }

  @v1 %{
    "/proc/self/cgroup" => "4:cpu,cpuacct:/docker/worker\n3:memory:/docker/worker\n",
    "/proc/self/mountinfo" =>
      "10 1 0:1 /docker/worker /cg/cpu,cpuacct rw - cgroup cgroup rw,cpu,cpuacct\n11 1 0:2 /docker/worker /cg/mem rw - cgroup cgroup rw,memory",
    "/cg/cpu,cpuacct/cpu.cfs_quota_us" => "150000",
    "/cg/cpu,cpuacct/cpu.cfs_period_us" => "100000",
    "/cg/cpu,cpuacct/cpu.stat" => "nr_periods 10\nnr_throttled 2\nthrottled_time 128000",
    "/cg/mem/memory.usage_in_bytes" => "850",
    "/cg/mem/memory.limit_in_bytes" => "1000",
    "/cg/mem/memory.oom_control" => "oom_kill_disable 0\nunder_oom 0\noom_kill 4"
  }

  defp sample(files, time \\ 0), do: Map.put(Cgroups.collect(&files[&1]), :at, time)
  defp report(files), do: VMConfig.report(nil, sample(files), @vm)

  test "Docker v2 limits alone are not evidence of pressure" do
    config = report(@v2)
    assert config.status == :available
    assert config.cpu.quota_cores == 1.0
    assert config.memory.limit_bytes == 256 * 1024 * 1024
    assert config.memory.used_pct == 1.16
    assert config.excess_schedulers == 7
    assert config.cpu.window == nil
    assert VMConfig.findings(config) == []
    refute Jason.encode!(config) =~ "/sys/"
  end

  test "v2 distinguishes throttled periods from time and detects new OOM kills" do
    files =
      Map.merge(@v2, %{
        "/sys/fs/cgroup/cpu.stat" => "nr_periods 4\nnr_throttled 2\nthrottled_usec 10041",
        "/sys/fs/cgroup/memory.current" => "260000000",
        "/sys/fs/cgroup/memory.events" => "oom_kill 1"
      })

    config = VMConfig.report(sample(@v2), sample(files, 450), @vm)
    assert config.window_ms == 450
    assert config.cpu.window.throttled_periods_pct == 50.0
    assert config.cpu.window.throttled_us == 10041
    assert config.memory.oom_kills_delta == 1

    assert [
             {_, %{type: :cgroup_oom_kill}},
             {_, %{type: :container_memory_pressure, severity: :critical}},
             {_, %{type: :cpu_throttling}}
           ] = VMConfig.findings(config)

    assert is_nil(report(files).memory.oom_kills_delta)
  end

  test "v1 supports split mounts, fractional quotas and nanoseconds" do
    config = report(@v1)
    assert config.cpu.version == 1
    assert config.cpu.quota_cores == 1.5
    assert config.cpu.throttled_us == 128
    assert config.memory.oom_kills == 4

    assert [{_, %{type: :container_memory_pressure, severity: :warning}}] =
             VMConfig.findings(config)
  end

  test "unlimited differs from missing and malformed controller values" do
    for files <- [
          Map.merge(@v1, %{
            "/cg/cpu,cpuacct/cpu.cfs_quota_us" => "-1",
            "/cg/mem/memory.limit_in_bytes" => "9223372036854771712"
          }),
          Map.merge(@v2, %{
            "/sys/fs/cgroup/cpu.max" => "max 100000",
            "/sys/fs/cgroup/memory.max" => "max"
          })
        ] do
      config = report(files)
      assert config.cpu.limit == :unlimited and config.memory.limit == :unlimited
      assert is_nil(config.memory.used_pct)
      assert VMConfig.findings(config) == []
    end

    config =
      report(
        Map.merge(@v2, %{
          "/sys/fs/cgroup/cpu.max" => "1 0",
          "/sys/fs/cgroup/memory.max" => "broken"
        })
      )

    assert config.status == :partial
    assert config.cpu.limit == :unknown and config.memory.limit == :unknown
    assert VMConfig.findings(config) == []
    assert report(%{}).status == :unavailable
    assert report(Map.put(@v2, "/proc/self/cgroup", "0::/../../private")).status == :unavailable
  end

  test "ancestor counters stay paired with their limits" do
    files =
      Map.merge(@v2, %{
        "/proc/self/cgroup" => "0::/service",
        "/sys/fs/cgroup/service/cpu.max" => "max 100000",
        "/sys/fs/cgroup/service/memory.max" => "536870912",
        "/sys/fs/cgroup/service/memory.current" => "0"
      })

    config = report(files)
    assert config.memory.ancestor_levels == 1 and config.memory.used_bytes == 3_108_864
    assert config.cpu.ancestor_levels == 1 and config.cpu.quota_cores == 1.0
  end

  test "resets, changed limits and idle windows do not invent throttling" do
    first = sample(@v1)

    for changes <- [
          %{periods: 9},
          %{throttled_periods: 1},
          %{throttled_us: 0},
          %{scope: :different}
        ] do
      second = %{first | cpu: Map.merge(first.cpu, changes), at: 500}
      assert VMConfig.report(first, second, @vm).cpu.window == nil
    end

    idle = VMConfig.report(first, %{first | at: 500}, @vm)
    assert idle.cpu.window.throttled_periods_pct == nil
    assert idle.memory.oom_kills_delta == 0
  end

  test "one period and unavailable measurements are insufficient for a CPU warning" do
    first = sample(@v2)
    last = %{first | cpu: %{first.cpu | periods: 1, throttled_periods: 1}, at: 100}
    assert VMConfig.findings(VMConfig.report(first, last, @vm)) == []
    assert VMConfig.report(first, first, @vm).cpu.window == nil
    missing = report(Map.delete(@v2, "/sys/fs/cgroup/cpu.stat"))
    assert missing.status == :partial
    assert VMConfig.findings(missing) == []
  end

  test "only known busy wait flags and values leave the VM" do
    opts = ~w(-sbwt none -sbwtdio long -sbwtdcpu secret -setcookie private -- -sbwt long)c
    assert VMConfig.busy_wait(opts) == %{normal: "none", dirty_io: "long", dirty_cpu: :default}
  end

  test "vm_config and diagnose are available to readers without cgroups or extra permissions" do
    reader = {:member, %{write: false, read_data: false, intrusive: false}}
    assert Enum.any?(Tools.list_for(reader), &(&1.name == "vm_config"))
    assert {:error, _} = Tools.call("vm_config", %{"path" => "/tmp"}, reader)
    assert {:ok, json} = Tools.call("vm_config", %{}, reader)
    report = Jason.decode!(json)
    assert report["schedulers_online"] > 0
    assert report["limits"]["process_count"]["limit"] > 0

    if :os.type() != {:unix, :linux} do
      assert report["status"] == "unsupported"
      assert report["findings"] == []
    end

    CortexEx.Diagnostics.Cache.clear()
    assert {:ok, json} = Tools.call("diagnose", %{"quick" => true}, reader)
    assert %{"vm_config" => %{"window_ms" => nil}} = Jason.decode!(json)
  end
end
