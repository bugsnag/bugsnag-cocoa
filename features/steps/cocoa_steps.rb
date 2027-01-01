Then('I wait for the fixture to process the response') do
  sleep 2
end

Then(/^on (arm|x86), (.+)/) do |step_arch, step_text|
  binary_arch = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.app.binaryArch')
  step(step_text) if binary_arch.start_with? step_arch
end

Then('the error payload field {string} is equal for error {int} and error {int}') do |key, index_a, index_b|
  Maze.check.true(request_fields_are_equal(key, index_a, index_b))
end

Then('the error payload field {string} is not equal for error {int} and error {int}') do |key, index_a, index_b|
  Maze.check.false(request_fields_are_equal(key, index_a, index_b))
end

def request_fields_are_equal(key, index_a, index_b)
  requests = Maze::Server.errors.remaining
  Maze.check.true(requests.length > index_a, "Not enough requests received to access index #{index_a}")
  Maze.check.true(requests.length > index_b, "Not enough requests received to access index #{index_b}")
  request_a = requests[index_a][:body]
  request_b = requests[index_b][:body]
  val_a = Maze::Helper.read_key_path(request_a, key)
  val_b = Maze::Helper.read_key_path(request_b, key)
  $logger.info "Comparing '#{val_a}' against '#{val_b}'"
  val_a.eql? val_b
end

Then('the exception {string} equals one of:') do |keypath, possible_values|
  value = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], "events.0.exceptions.0.#{keypath}")
  Maze.check.includes(possible_values.raw.flatten, value)
end

Then('the error is an OOM event') do
  steps %(
    Then the exception "message" equals "The app was likely terminated by the operating system while in the foreground"
    And the exception "errorClass" equals "Out Of Memory"
    And the exception "type" equals "cocoa"
    And the error payload field "events.0.exceptions.0.stacktrace" is an array with 0 elements
    And the event "severity" equals "error"
    And the event "severityReason.type" equals "outOfMemory"
    And the event "unhandled" is true
  )
end

Then('the error is valid for the error reporting API') do
  platform = Maze::Helper.get_current_platform
  case platform
  when 'ios'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "iOS Bugsnag Notifier" notifier
      Then the breadcrumb timestamps are valid for the event
    )
  when 'macos'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "OSX Bugsnag Notifier" notifier
      Then the breadcrumb timestamps are valid for the event
    )
  when 'watchos'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "watchOS Bugsnag Notifier" notifier
      Then the breadcrumb timestamps are valid for the event
    )
  else
    raise "Unknown platform: #{platform}"
  end
end

Then('the error is valid for the error reporting API ignoring breadcrumb timestamps') do
  platform = Maze::Helper.get_current_platform
  case platform
  when 'ios'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "iOS Bugsnag Notifier" notifier
    )
  when 'macos'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "OSX Bugsnag Notifier" notifier
    )
  when 'watchos'
    steps %(
      Then the error is valid for the error reporting API version "4.0" for the "watchOS Bugsnag Notifier" notifier
    )
  else
    raise "Unknown platform: #{platform}"
  end
  payload = Maze::Server.errors.current[:body]
  payload['events'].each do |event|
    session = event['session']
    # verify that the session contains the expected keys
    Maze.check.equal(session.keys.sort, %w[events id startedAt]) unless session.nil?
    Maze.check.equal(session['events'].keys.sort, %w[handled unhandled]) unless session.nil?
  end
end

Then('the session is valid for the session reporting API') do
  platform = Maze::Helper.get_current_platform
  case platform
  when 'ios'
    steps %(
      Then the session is valid for the session reporting API version "1.0" for the "iOS Bugsnag Notifier" notifier
    )
  when 'macos'
    steps %(
      Then the session is valid for the session reporting API version "1.0" for the "OSX Bugsnag Notifier" notifier
    )
  when 'watchos'
    steps %(
      Then the session is valid for the session reporting API version "1.0" for the "watchOS Bugsnag Notifier" notifier
    )
  else
    raise "Unknown platform: #{platform}"
  end
  payload = Maze::Server.sessions.current[:body]
  # verify that the payload contains the expected keys
  Maze.check.equal(payload.keys.sort, %w[app device notifier sessions])
  # verify that each session contains the expected keys
  payload['sessions'].each do |session|
    Maze.check.equal(session.keys.sort, %w[id startedAt user])
  end
end

Then('the breadcrumb timestamps are valid for the event') do
  device = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.device')
  unless device['time'].nil?
    breadcrumbs = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.breadcrumbs')
    breadcrumbs.each do |breadcrumb|
      Maze.check.operator(breadcrumb['timestamp'], :<=, device['time'])
    end
  end
end

Then('the stacktrace is valid for the event') do
  stacktrace = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.exceptions.0.stacktrace')
  # values that are required for symbolication to work
  keys = %w[frameAddress machoFile machoLoadAddress machoUUID machoVMAddress]
  stacktrace.each_with_index do |frame, i|
    keys.each do |key|
      Maze.check.not_nil(frame[key], "Stack frame #{i} is missing #{key}")
    end
  end
end

Then('the event has no stacktrace') do
  stacktrace = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.exceptions.0.stacktrace')
  Maze.check.equal(stacktrace, [], 'Expected stacktrace to be empty')
end

Then('the event has no threads') do
  threads = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.threads')
  Maze.check.equal(threads, [], 'Expected threads to be empty')
end

Then('the event has no user') do
  user = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.user')
  Maze.check.equal(user, nil, 'Expected user to be empty')
end

Then('the thread information is valid for the event') do
  # verify that thread/stacktrace information was captured at all
  thread_traces = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.threads')
  stack_traces = Maze::Helper.read_key_path(Maze::Server.errors.current[:body], 'events.0.exceptions.0.stacktrace')
  Maze.check.not_nil(thread_traces, 'No thread trace recorded')
  Maze.check.not_nil(stack_traces, 'No thread trace recorded')
  Maze.check.true(stack_traces.count() > 0, 'Expected stacktrace collected to be > 0')
  Maze.check.true(thread_traces.count() > 0, 'Expected number of threads collected to be > 0')

  # verify threads are recorded and contain plausible information (id, type, stacktrace)
  thread_traces.each do |thread|
    Maze.check.not_nil(thread['id'], "Thread ID missing for #{thread}")
    Maze.check.equal('cocoa', thread['type'], "Thread type does not equal 'cocoa' for #{thread}")
    stacktrace = thread['stacktrace']
    Maze.check.not_nil(stacktrace, "Stacktrace is null for #{thread}")
    stack_traces.each do |frame|
      Maze.check.not_nil(frame['method'], "Method is null for frame #{frame}")
    end
  end

  # verify the errorReportingThread is present and set for only oine thread
  err_thread_count = 0
  err_thread_trace = nil
  thread_traces.each.with_index do |thread, index|
    if thread['errorReportingThread'] == true
      err_thread_count += 1
      err_thread_trace = thread['stacktrace']
    end
  end
  Maze.check.equal(1,
                   err_thread_count,
                   "Expected errorReportingThread to be reported once for threads #{thread_traces}")

  # verify the errorReportingThread stacktrace matches the exception stacktrace
  stack_traces.each_with_index do |frame, index|
    thread_frame = err_thread_trace[index]
    Maze.check.equal(frame,
                     thread_frame,
                     "Thread and stacktrace differ at #{index}. Stack=#{frame}, thread=#{thread_frame}")
  end
end

Then('the event has a critical thermal state breadcrumb') do
  breadcrumbs = Maze::Server.errors.current[:body]['events'].first['breadcrumbs']
  found = false
  breadcrumbs.each do |crumb|
    found = true if crumb['type'].eql?('state') &&
                 ['nominal', 'fair', 'serious'].include?(crumb['metaData']['from']) &&
                 crumb['metaData']['to'].eql?('critical') &&
                 crumb['name'].eql?('Thermal State Changed')
  end
  raise("No thermal breadcrumb present in: #{breadcrumbs}") unless found
end

# Checks that the newest breadcrumb named "<prefix> <number>" is at least the number recorded by the
# fixture, i.e. that no breadcrumb the app had finished leaving is missing from the event.
Then('the event contains the last {string} breadcrumb recorded in {string}') do |prefix, key_path|
  event = Maze::Server.errors.current[:body]['events'].first
  recorded = Maze::Helper.read_key_path(event, key_path)
  Maze.check.not_nil(recorded, "#{key_path} is missing from the event")
  numbers = event['breadcrumbs'].filter_map do |crumb|
    match = /\A#{Regexp.escape(prefix)} (\d+)\z/.match(crumb['name'])
    match[1].to_i if match
  end
  Maze.check.true(!numbers.empty?, "No \"#{prefix}\" breadcrumbs in the event")
  Maze.check.operator(numbers.last, :>=, recorded,
                      "The last \"#{prefix}\" breadcrumb is #{numbers.last} but #{recorded} had been left")
end

def backup_expected_excluded_value(setting)
  # config.fileBackupSupport=true means excludeFromBackup=0, false/default means 1.
  setting == 'true' ? 0 : 1
end

def backup_value_as_int(value)
  case value
  when TrueClass
    1
  when FalseClass
    0
  else
    value.to_i
  end
end

Then('the backup metadata snapshot is consistent for setting {string}') do |setting|
  body = Maze::Server.errors.current[:body]
  summary = Maze::Helper.read_key_path(body, 'events.0.metaData.backupSummary')
  paths = Maze::Helper.read_key_path(body, 'events.0.metaData.backupPaths')

  Maze.check.not_nil(summary, 'Expected backupSummary metadata to be present')
  Maze.check.not_nil(paths, 'Expected backupPaths metadata to be present')

  expected_excluded = backup_expected_excluded_value(setting)
  Maze.check.equal(expected_excluded,
                   backup_value_as_int(summary['expectedExcludedFromBackup']),
                   'Unexpected expectedExcludedFromBackup value')
  Maze.check.equal(0,
                   backup_value_as_int(summary['missingRequiredPathCount']),
                   'Expected all required SDK-managed paths to exist')
  Maze.check.equal(1,
                   backup_value_as_int(summary['jsonIntegrityOk']),
                   'Expected state/config JSON files to remain readable')

  paths.each do |name, details|
    required = backup_value_as_int(details['required']) == 1
    next unless required

    Maze.check.equal(1,
                     backup_value_as_int(details['exists']),
                     "Expected required path '#{name}' to exist")
    Maze.check.equal(1,
                     backup_value_as_int(details['matchesExpectation']),
                     "Expected required path '#{name}' to match backup metadata expectation: #{details}")
  end
  
  Maze.check.equal(0,
      backup_value_as_int(summary['invalidPathCount']),
      "Expected all checked SDK-managed paths to match backup metadata expectation: #{paths}")
  
  if backup_value_as_int(summary['unrelatedPathChecked']) == 1
    Maze.check.equal(1,
                     backup_value_as_int(summary['unrelatedPathUnchanged']),
                     'Expected unrelated non-SDK file metadata to remain unchanged')
  end
end
