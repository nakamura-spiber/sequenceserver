# frozen_string_literal: true

require 'rest-client'

module SequenceServer
  # The standalone sharing endpoint only runs on an explicit user submission.
  # A managed deployment cannot enable it with a legacy cloud_share_url.
  module CloudShare
    def self.enabled?
      !Consistency.managed? && SequenceServer.config[:cloud_share_url].to_s.start_with?('https://', 'http://')
    end

    def self.upload(job, email)
      fail ArgumentError, 'Cloud sharing disabled' unless enabled?

      job.as_archived_file do |archive|
        RestClient.post(SequenceServer.config[:cloud_share_url],
                        shared_job: { sender: { email: email }, archived_job_file: archive, original_job_id: job.id })
                  .body
      end
    end

    def share_report
      halt 404 if Consistency.managed?
      halt 503, { errors: ['Cloud sharing is disabled.'] }.to_json unless CloudShare.enabled?

      data = share_parameters
      CloudShare.upload(shareable_job(data['job_id']), data['sender_email'])
    rescue RestClient::ExceptionWithResponse => e
      handle_share_error(e.response)
    rescue RestClient::Exception, SystemCallError
      halt 503, { errors: ['The sharing service is unavailable. Please try again later.'] }.to_json
    end

    private

    def share_parameters
      data = JSON.parse(request.body.read)
      return data if data.is_a?(Hash)

      halt 400, { errors: ['Invalid sharing request.'] }.to_json
    rescue JSON::ParserError
      halt 400, { errors: ['Invalid sharing request.'] }.to_json
    end

    def shareable_job(id)
      job = Job.fetch(id) if id.is_a?(String)
      halt 404, { errors: ['Job not found.'] }.to_json unless job
      halt 422, { errors: ['The job is not finished.'] }.to_json unless job.done?
      job
    end

    def handle_share_error(response)
      case response.code
      when 413
        halt 413, { errors: ['These results are too large to share.'] }.to_json
      when 422
        halt 422, response.body
      else
        halt 502, { errors: ['Unexpected response from the sharing service.'] }.to_json
      end
    end
  end
end
