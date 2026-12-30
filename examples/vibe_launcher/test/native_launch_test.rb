# frozen_string_literal: true

# Compatibility entry point: the native adapter is now covered by the
# process-free ordinary suite. The real-Git journey remains explicitly runnable
# as native_launch_smoke.rb, outside the fast test loop.
require_relative "../../../test/ordinary_execution"
require_relative "../../../test/native_vibe_worker_test"
