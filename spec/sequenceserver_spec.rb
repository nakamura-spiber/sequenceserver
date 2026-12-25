require 'spec_helper'

# Test the main module, startup process, etc.
module SequenceServer
  describe 'SequenceServer' do

    # Clear config and databases before each test.
    before :each do
      @config = nil
      Database.clear
    end

    it 'prints managed startup addresses without a reverse DNS lookup' do
      allow(Consistency).to receive(:managed?).and_return(true)
      allow(SequenceServer).to receive(:server_url).and_return('http://127.0.0.1:4567')
      allow(SequenceServer).to receive(:ip_address).and_return('192.0.2.1')
      allow(SequenceServer).to receive(:config).and_return(port: 4567)
      allow(SequenceServer).to receive(:open_in_browser)
      expect(SequenceServer).not_to receive(:hostname)
      expect(Resolv).not_to receive(:getname)
      expect { SequenceServer.on_start }.to output(
        a_string_including('SequenceServer is ready.', 'http://192.0.2.1:4567')
      ).to_stdout
    end

    it 'shows the hostname when available at standalone startup' do
      allow(SequenceServer).to receive(:server_url).and_return('http://127.0.0.1:4567')
      allow(SequenceServer).to receive(:ip_address).and_return('192.0.2.1')
      allow(SequenceServer).to receive(:config).and_return(port: 4567)
      allow(SequenceServer).to receive(:open_in_browser)
      expect(SequenceServer).to receive(:hostname).once.and_return('local.example')
      expect { SequenceServer.on_start }.to output(a_string_including('http://local.example:4567')).to_stdout
    end

    it 'still offers the normal setup path when the executable cannot be started' do
      allow(SequenceServer).to receive(:sys).and_raise(Errno::ENOENT)
      expect { SequenceServer.init }.to raise_error(BLAST_NOT_INSTALLED_OR_NOT_EXECUTABLE)
    end

    # bin, if set, should be a _directory_ that exists
    it 'raises appropriate error if bin incorrectly set' do
      # Raise if bin dir is not a directory.
      expect do
        SequenceServer.init(bin: __FILE__)
      end.to raise_error(ENOENT)

      # Raise if bin dir does not exist.
      expect do
        SequenceServer.init(bin: '/foo/bar')
      end.to raise_error(ENOENT)
    end

    # database_dir is compulsory
    it 'raises appropriate error if database_dir not set' do
      expect do
        SequenceServer.init(database_dir: nil)
      end.to raise_error(DATABASE_DIR_NOT_SET)
    end

    # database_dir, when set, should be a _directory_ that exists.
    it 'raises appropriate error if database_dir incorrectly set' do
      # Raise if database_dir is not a directory.
      expect do
        SequenceServer.init(database_dir: __FILE__)
      end.to raise_error(ENOENT)

      # Raise if database_dir does not exist.
      expect do
        SequenceServer.init(database_dir: '/foo/bar')
      end.to raise_error(ENOENT)
    end

    # database_dir, when correctly set, should contain at least one BLAST+
    # database.
    it "raises appropriate error if database_dir doesn't contain any BLAST+"\
       'database' do
      expect do
        database_dir_no_db = File.join(__dir__, 'database', 'unformatted',
                                       'Cardiocondyla_obscurior')
        SequenceServer.init(database_dir: database_dir_no_db)
      end.to raise_error(NO_BLAST_DATABASE_FOUND)
    end

    # num_threads, if set, should a number not less than 1.
    it 'raises appropriate error if num_threads incorrectly set' do
      # Raise if not a number.
      expect do
        SequenceServer.init(database_dir: File.join(__dir__, 'database'), num_threads: 'foo')
      end.to raise_error(NUM_THREADS_INCORRECT)

      # Raise if less than 1.
      expect do
        SequenceServer.init(database_dir: File.join(__dir__, 'database'), num_threads: 0)
      end.to raise_error(NUM_THREADS_INCORRECT)
    end

    # extension file, if set, should be a _file_ that exists.
    it 'raises appropriate error if require incorrectly set' do
      # Raise if not found.
      expect do
        SequenceServer.init(require: 'foo/bar')
      end.to raise_error(ENOENT)

      # Raise if directory.
      expect do
        SequenceServer.init(require: __dir__)
      end.to raise_error(ENOENT)
    end

    it 'has a list of databases after startup' do
      SequenceServer.init(database_dir:
                          File.join(__dir__, 'database', 'v5', 'sample'))
      Database.all.should_not be_empty
      Database.all.length.should == 4
    end

    describe '--optimistic' do
      it 'scans for DB incompatibilities by default' do
        allow(SequenceServer).to receive(:check_database_compatibility)

        SequenceServer.init(
          database_dir: File.join(__dir__, 'database', 'v5', 'sample')
        )

        expect(SequenceServer).to have_received(:check_database_compatibility).once
      end

      it 'scans does not scan for DB incompatibilities in optimistic mode' do
        allow(SequenceServer).to receive(:check_database_compatibility)

        SequenceServer.init(
          database_dir: File.join(__dir__, 'database', 'v5', 'sample'),
          optimistic: true
        )

        expect(SequenceServer).to_not have_received(:check_database_compatibility)
      end
    end
  end
end
