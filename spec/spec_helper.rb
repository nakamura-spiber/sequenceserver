require 'simplecov'
require 'capybara/rspec'
require 'selenium-webdriver'
require 'capybara-screenshot/rspec'
require 'tmpdir'

Dir[File.expand_path('spec/support/**/*.rb')].sort.each { |file| require file }

# Start SimpleCov.
SimpleCov.start

# Load SequenceServer in testing mode.
ENV['RACK_ENV'] = 'test'
ENV.delete('SEQUENCE_SERVER_JOB_MODE')
require 'sequenceserver'

# Never use a developer's job directory, config or managed worker files.
test_root = Dir.mktmpdir('sequenceserver-spec-', File.realpath(Dir.tmpdir))
owner = Process.pid
at_exit { FileUtils.remove_entry(test_root) if Process.pid == owner && File.directory?(test_root) }
SequenceServer.send(:remove_const, :DOTDIR)
SequenceServer::DOTDIR = File.join(test_root, 'jobs')
FileUtils.mkdir_p(SequenceServer::DOTDIR)
FileUtils.cp_r(Dir[File.join(__dir__, 'dotdir', '{blast,diamond}_*')], SequenceServer::DOTDIR)
SequenceServer.send(:remove_const, :DEFAULT_CONFIG_FILE)
SequenceServer::DEFAULT_CONFIG_FILE = File.join(test_root, 'test.yml')
test_config = { database_dir: File.join(__dir__, 'database/v5/sample'), check_for_updates: false }
File.write(SequenceServer::DEFAULT_CONFIG_FILE, test_config.to_yaml)

Capybara.app = SequenceServer
Capybara.server = :webrick
Capybara.default_max_wait_time = 15

chrome_options = Selenium::WebDriver::Chrome::Options.new
chrome_options.add_preference('download.default_directory', DownloadHelpers::DOWNLOADS_DIR)
chrome_options.add_preference('profile.default_content_setting_values.automatic_downloads', 1)
chrome_options.add_argument('--window-size=1920,1200')

Capybara.register_driver :chrome do |app|
  driver = Capybara::Selenium::Driver.new(
    app,
    browser: :chrome,
    options: chrome_options
  )
  driver.singleton_class.prepend(ChromeStorage)
  driver
end

Capybara.register_driver :headless_chrome do |app|
  options = chrome_options.dup
  options.add_argument('--headless')

  driver = Capybara::Selenium::Driver.new(
    app,
    browser: :chrome,
    options: options
  )
  driver.singleton_class.prepend(ChromeStorage)
  driver
end

Capybara.default_driver = ENV['BROWSER_DEBUG'] ? :chrome : :headless_chrome
Capybara.javascript_driver = ENV['BROWSER_DEBUG'] ? :chrome : :headless_chrome

Capybara::Screenshot.instance_variable_set :@capybara_root, File.join(__dir__, 'tmp')
Capybara::Screenshot.register_driver :headless_chrome do |driver, path|
  driver.browser.save_screenshot(path)
end

RSpec.configure do |config|
  # Explicitly enable should syntax of rspec.
  config.expect_with :rspec do |expectations|
    expectations.syntax = %i[should expect]
  end

  # To use url_encode function in import_spec.
  config.include ERB::Util, type: :feature

  # For file downloading.
  config.include DownloadHelpers, type: :feature

  # Setup capybara tests.
  config.before :context, type: :feature do |_context|
    FileUtils.mkdir_p DownloadHelpers::DOWNLOADS_DIR
  end

  config.after :example, type: :feature do
    clear_downloads
  end

  config.after :context, type: :feature do
    FileUtils.rm_rf Dir[File.join(SequenceServer::DOTDIR, '*-*-*-*-*')]
  end

  config.after :context do
    SequenceServer::Database.clear
    SequenceServer::Consistency.store = SequenceServer::Consistency::Store.standalone(SequenceServer::DOTDIR)
  end
end
