require 'tempfile'
require 'fileutils'

module SequenceServer
  SYS_FAILURE_DIAGNOSTIC_BYTES = 64 * 1024

  # Search callers supply an argument vector. Existing trusted internal command
  # strings remain supported until their owning component adopts vectors too.
  def self.sys(command, options = {})
    if command.is_a?(Array) && (command.empty? || !command.all? { |arg| arg.is_a?(String) })
      raise ArgumentError, 'Invalid command vector'
    end
    captures = { stdout: Tempfile.new('sequenceserver-sys'),
                 stderr: Tempfile.new('sequenceserver-sys') }
    logger.debug('Executing a local tool')
    environment = {}
    environment['PATH'] = options[:path] if options[:path]
    spawn_options = { out: captures[:stdout].path, err: captures[:stderr].path }
    spawn_options[:chdir] = options[:dir] if options[:dir] && Dir.exist?(options[:dir])
    pid = if command.is_a?(Array)
            Process.spawn(environment, [command.first, command.first],
                          *command.drop(1), **spawn_options)
          else
            Process.spawn(environment, command, **spawn_options)
          end
    _, status = Process.wait2(pid)
    values = {}
    captures.each do |channel, temporary|
      if options[channel]
        FileUtils.mkdir_p(File.dirname(options[channel]))
        FileUtils.copy_file(temporary.path, options[channel])
        # Successful archives/reports stay out of the Ruby heap. Failures retain
        # only a bounded prefix for callers such as makeblastdb's CLI diagnostic;
        # the complete channel still belongs to the supplied file.
        values[channel] = status.success? ? '' :
          File.binread(temporary.path, SYS_FAILURE_DIAGNOSTIC_BYTES)
      else
        values[channel] = File.read(temporary.path)
      end
    end
    return values.values if status.success?

    code = status.exitstatus || (128 + status.termsig.to_i)
    raise CommandFailed.new(code, **values)
  ensure
    captures&.each_value(&:close!)
  end
end
