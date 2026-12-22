ExUnit.start()

# Keep the shared audit store alive between tests. Lazy startup links the
# Agent to the first test process, which can exit during the next reset.
{:ok, _} = CortexEx.Users.Store.Memory.start_link()
