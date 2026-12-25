require 'spec_helper'

require 'rack/test'

# Basic unit tests for HTTP / Rack interface.
module SequenceServer
  RSpec.describe 'Routes' do
    ENV['RACK_ENV'] = 'test'
    include Rack::Test::Methods

    before do
      SequenceServer.init(database_dir: "#{__dir__}/database/v5/sample")
    end

    let 'app' do
      SequenceServer
    end

    context 'POST /' do
      before :each do
        get '/' # make a request so we have an env with CSRF token
        @params = {
          'sequence'  => 'AGCTAGCTAGCT',
          'databases' => [Database.first.id],
          'method'    => (Database.first.type == 'protein' ? 'blastp' : 'blastn'),
          '_csrf'     => Rack::Csrf.token(last_request.env)
        }
      end

      it 'returns Bad Request (400) if no blast method is provided' do
        @params.delete('method')
        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if no input sequence is provided' do
        @params.delete('sequence')
        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if no database id is provided' do
        @params.delete('databases')
        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if an empty database list is provided' do
        @params['databases'].pop

        # ensure the list of databases is empty
        @params['databases'].should be_empty

        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if incorrect database id is provided' do
        @params['databases'] = ['123']
        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if an incorrect blast method is supplied' do
        @params['method'] = 'foo'
        post '/', @params
        last_response.status.should == 400
      end

      it 'returns Bad Request (400) if incorrect advanced params are supplied' do
        @params['advanced'] = '-word_size 5; rm -rf /'
        post '/', @params
        last_response.status.should == 400
      end

      it 'redirects to /:jobid (302) when correct method, sequence, and database ids are'\
        'provided but no advanced params' do
        post '/', @params
        last_response.should be_redirect
        last_response.status.should eq 302

        @params['advanced'] = '  '
        post '/', @params
        last_response.should be_redirect
        last_response.status.should == 302
      end

      it 'redirects to /jobid (302) when correct method, sequence, and database ids and'\
        'advanced params are provided' do
        @params['advanced'] = '-evalue 1'
        post '/', @params
        last_response.should be_redirect
        last_response.status.should == 302
      end

      # Job#initialize and BLAST::Job#initialize also read :id, :xml and
      # :num_threads. Those end up in file paths and the shell command, so the
      # route must not forward them from the request.
      it 'ignores id, xml and num_threads request parameters' do
        @params['id'] = '../not-a-job'
        @params['xml'] = __FILE__
        @params['num_threads'] = '4 extra'
        post '/', @params
        last_response.status.should == 302

        jid = last_response.location.split('/').last
        jid.should_not == '../not-a-job'
        job = Job.fetch(jid)
        job.should_not be_nil
        job.imported_xml_file.should be_nil
        expect(job.command.each_cons(2).to_a).to include(["-num_threads", SequenceServer.config[:num_threads].to_s])
        job.command.should_not include('extra')
      end
    end

    context 'POST /get_sequence' do
      before :each do
        get '/' # make a request so we have an env with CSRF token
        @csrf_token = Rack::Csrf.token(last_request.env)
      end

      let(:job) do
        SequenceServer::BLAST::Job.new(
          sequence: ">test\nACGT",
          databases: [SequenceServer::Database.ids[1]],
          method: 'blastp'
        )
      end

      it 'requires a saved job identity in managed mode instead of accepting arbitrary database ids' do
        allow(Consistency).to receive(:store).and_return(Consistency::Store.new)
        expect(Sequence::Retriever).not_to receive(:new)
        post '/get_sequence', {
          '_csrf' => @csrf_token,
          'sequence_ids' => 'contig1',
          'database_ids' => Database.first.id.to_s
        }
        expect(last_response.status).to eq(404)
      end

      it 'accepts upstream requests by database ID in standalone mode' do
        database = Database.first.id.to_s
        allow(SequenceServer).to receive(:sys).and_return(["N/A\tcontig1\tcontig1\tExample\tAAA\n", ''])
        get '/get_sequence/', sequence_ids: 'contig1', database_ids: database
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)['sequences'].first['id']).to eq('contig1')
        post '/get_sequence', _csrf: @csrf_token, sequence_ids: 'contig1', database_ids: database
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq(">contig1 Example\nAAA\n")
      end

      it 'rejects incomplete standalone requests without invoking the retriever' do
        expect(Sequence::Retriever).not_to receive(:new)
        post '/get_sequence', _csrf: @csrf_token, database_ids: Database.first.id
        expect(last_response.status).to eq(422)
        get '/get_sequence/', sequence_ids: 'contig1'
        expect(last_response.status).to eq(422)
      end

      it 'rejects unknown job identities before any sequence lookup' do
        expect(Sequence::Retriever).not_to receive(:new)
        post '/get_sequence', {
          '_csrf' => @csrf_token,
          'job_id' => '00000000-0000-4000-8000-000000000099',
          'sequence_ids' => "invalid_sequence_id';sleep 30;"
        }
        expect(last_response.status).to eq(404)
      end

      it 'does not evaluate shell-looking sequence ids on a queued job' do
        expect(Sequence::Retriever).not_to receive(:new)
        post '/get_sequence', {
          '_csrf' => @csrf_token,
          'job_id' => job.id,
          'sequence_ids' => "invalid_sequence_id';sleep 30;"
        }
        expect(last_response.status).to eq(409)
      end
    end
  end
end
