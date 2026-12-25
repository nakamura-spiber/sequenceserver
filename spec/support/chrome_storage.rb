# frozen_string_literal: true

# Capybara 3.40 clears "*" between examples. Newer Chrome versions require
# an actual origin. Restrict that reset to the current test server.
module ChromeStorage
  private

  def execute_cdp(command, params = {})
    if command == 'Storage.clearDataForOrigin' && params[:origin] == '*' && session&.server
      params = params.merge(origin: session.server.base_url)
    end
    super(command, params)
  end
end
