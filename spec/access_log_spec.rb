require 'stringio'
require 'sequenceserver/access_log'

RSpec.describe SequenceServer::AccessLog do
  it 'uses the socket peer and strips the query; never reads headers or bodies' do
    request = double(peeraddr: ['AF_INET', 4567, 'peer', '10.1.2.3'],
                     request_method: 'GET',
                     path: '/12345678-1234-4234-8234-123456789abc.json?sequence=PRIVATE')
    expect(request).not_to receive(:[])
    output = StringIO.new
    described_class.write(output, request, double(status: 202),
                          now: Time.utc(2026, 12, 6))
    line = JSON.parse(output.string)
    expect(line).to eq('time' => '2026-12-06T00:00:00.000000Z',
                       'remote_addr' => '10.1.2.3', 'method' => 'GET',
                       'path' => '/12345678-1234-4234-8234-123456789abc.json',
                       'status' => 202)
    expect(output.string).not_to include('PRIVATE')
  end

  it 'emits one parseable line even for control characters in an untrusted path' do
    output = StringIO.new
    request = double(peeraddr: ['AF_INET', 4567, 'localhost', '127.0.0.1'],
                     request_method: 'GET', path: "/bad\npath")
    described_class.write(output, request, double(status: 404))
    expect(output.string.lines.size).to eq(1)
    expect(JSON.parse(output.string)['remote_addr']).to eq('127.0.0.1')
  end
end
