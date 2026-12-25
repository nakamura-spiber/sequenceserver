require 'spec_helper'
require 'tmpdir'
require 'rbconfig'

RSpec.describe 'local tool argument vectors' do
  it 'passes shell-looking user text literally without creating the target file' do
    Dir.mktmpdir do |root|
      target = File.join(root, 'injected')
      literal = "x;touch #{target}"
      out, = SequenceServer.sys([RbConfig.ruby, '-e', 'print ARGV.fetch(0)', literal])
      expect(out).to eq(literal)
      expect(File.exist?(target)).to eq(false)
    end
  end

  it 'does not use a shell for a one-element vector containing shell syntax' do
    Dir.mktmpdir do |root|
      target = File.join(root, 'injected')
      expect { SequenceServer.sys(["touch #{target}; true"]) }.to raise_error(Errno::ENOENT)
      expect(File.exist?(target)).to eq(false)
    end
  end

  it 'keeps large file output out of the returned in-memory channel' do
    Dir.mktmpdir do |root|
      target = File.join(root, 'archive')
      out, error = SequenceServer.sys(
        [RbConfig.ruby, '-e', 'STDOUT.write("x" * 2_000_000)'], stdout: target
      )
      expect(out).to eq('')
      expect(error).to eq('')
      expect(File.size(target)).to eq(2_000_000)
    end
  end

  it 'preserves complete file channels but bounds returned failure diagnostics' do
    Dir.mktmpdir do |root|
      output = File.join(root, 'stdout')
      diagnostic = File.join(root, 'stderr')
      prefix = 'Duplicate seq_ids are found'
      script = 'STDOUT.write("o" * 2_000_000); ' \
               'STDERR.write(ARGV.fetch(0) + "e" * 2_000_000); exit 7'
      expect do
        SequenceServer.sys([RbConfig.ruby, '-e', script, prefix],
                           stdout: output, stderr: diagnostic)
      end.to raise_error(SequenceServer::CommandFailed) { |error|
        expect(error.exitstatus).to eq(7)
        expect(error.stdout).to eq('o' * 65_536)
        expect(error.stderr).to eq(prefix + 'e' * (65_536 - prefix.bytesize))
      }
      expect(File.size(output)).to eq(2_000_000)
      expect(File.size(diagnostic)).to eq(2_000_000 + prefix.bytesize)
    end
  end

  it 'retains failure status and bounded diagnostics for callers without logging commands' do
    expect do
      SequenceServer.sys([RbConfig.ruby, '-e', 'STDERR.write("fixture failure");exit 7'])
    end.to raise_error(SequenceServer::CommandFailed) { |error|
      expect(error.exitstatus).to eq(7)
      expect(error.stderr).to eq('fixture failure')
    }
  end
end
