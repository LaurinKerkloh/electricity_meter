require "test_helper"
require "fugit"

class NextcloudExportJobTest < ActiveJob::TestCase
  PASSWORD = "app-password"

  setup do
    @requests = []
    @response = Net::HTTPCreated.new("1.1", "201", "Created")
    stub_http
    stub_password(PASSWORD)
  end

  teardown do
    Net::HTTP.define_singleton_method(:start, @original_start)
    Rails.application.credentials.singleton_class.remove_method(:dig)
  end

  test "uploads last week's readings of both meters, Solar first" do
    insert_reading("house", "2026-11-08 23:59:59", 1, 1) # previous week
    insert_reading("house", "2026-11-15 23:59:59", "31300.0001", 5)
    insert_reading("house", "2026-11-09 00:00:05", "31215.7441", 484) # higher id, earlier time
    insert_reading("solar", "2026-11-10 12:00:00", "100.5", -20)
    insert_reading("house", "2026-11-12 08:00:00.734", "31216.1", 300)
    insert_reading("house", "2026-11-13 08:00:00", nil, nil)
    insert_reading("house", "2026-11-16 00:00:00", 2, 2) # this week

    travel_to(Time.utc(2026, 11, 16, 6)) { NextcloudExportJob.perform_now }

    assert_equal %w[202646Solar.csv 202646Haus.csv], @requests.map { File.basename(it.path) }
    assert_equal %(100.5000,-20,"2026-11-10 12:00:00"\n), @requests.first.body
    assert_equal <<~CSV, @requests.last.body
      31300.0001,5,"2026-11-15 23:59:59"
      31215.7441,484,"2026-11-09 00:00:05"
      31216.1000,300,"2026-11-12 08:00:00"
      ,,"2026-11-13 08:00:00"
    CSV
  end

  test "sends an authenticated PUT to the stromzaehler WebDAV folder" do
    travel_to(Time.utc(2026, 11, 16, 6)) { NextcloudExportJob.perform_now }

    request = @requests.first
    assert_kind_of Net::HTTP::Put, request
    assert_equal "https://cloud.kerk-loh.de/remote.php/dav/files/stromzaehler/Stromzaehler/202646Solar.csv", request.uri.to_s
    assert_equal "text/csv", request["Content-Type"]
    assert_equal "Basic #{Base64.strict_encode64("stromzaehler:#{PASSWORD}")}", request["Authorization"]
  end

  test "uploads empty files for a week without readings" do
    travel_to(Time.utc(2026, 11, 16, 6)) { NextcloudExportJob.perform_now }

    assert_equal ["", ""], @requests.map(&:body)
  end

  test "names files by calendar year and unpadded ISO week" do
    # Last week is 2026-12-28 to 2027-01-03, ISO week 53 of 2026.
    travel_to(Time.utc(2027, 1, 4, 6)) { NextcloudExportJob.perform_now }
    # Last week is 2025-12-29 to 2026-01-04: ISO week 1 of 2026, but the calendar year
    # of the day 7 days ago is 2025.
    travel_to(Time.utc(2026, 1, 5, 6)) { NextcloudExportJob.perform_now }
    travel_to(Time.utc(2026, 1, 12, 6)) { NextcloudExportJob.perform_now }

    assert_equal %w[202653Solar.csv 202653Haus.csv 20251Solar.csv 20251Haus.csv 20262Solar.csv 20262Haus.csv],
      @requests.map { File.basename(it.path) }
  end

  test "uses UTC week boundaries regardless of config.time_zone" do
    insert_reading("house", "2026-11-15 23:30:00", 1, 1) # Monday 00:30 in Berlin, still last week in UTC

    travel_to(Time.utc(2026, 11, 16, 6)) { NextcloudExportJob.perform_now }

    assert_equal %(1.0000,1,"2026-11-15 23:30:00"\n), @requests.last.body
  end

  test "raises when the upload fails" do
    @response = Net::HTTPUnauthorized.new("1.1", "401", "Unauthorized")

    error = assert_raises(RuntimeError) { NextcloudExportJob.perform_now }
    assert_match "401", error.message
  end

  test "raises without a password in the credentials" do
    stub_password(nil)

    assert_raises(RuntimeError) { NextcloudExportJob.perform_now }
    assert_empty @requests
  end

  test "is scheduled for Mondays at 06:00 UTC" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml")).dig("production", "nextcloud_export")

    assert_equal "NextcloudExportJob", schedule["class"]
    cron = Fugit.parse(schedule["schedule"])
    # Without an explicit zone, Solid Queue would use config.time_zone (Europe/Berlin).
    assert_equal "UTC", cron.timezone&.name
    next_run = cron.next_time(Time.utc(2026, 12, 18, 12)).to_t.utc
    assert_equal Time.utc(2026, 12, 21, 6), next_run
  end

  private

  # Raw SQL, like the stored meter data: no time zone conversion, and no
  # after_commit callback (which would switch devices).
  def insert_reading(meter, time, reading, current_power)
    ActiveRecord::Base.connection.exec_insert(<<~SQL, "SQL", [meter, time, reading, current_power, time, time])
      INSERT INTO electricity_meter_readings (meter, time, reading, current_power, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
    SQL
  end

  def stub_http
    @original_start = Net::HTTP.method(:start)
    test = self
    http = Object.new
    http.define_singleton_method(:request) do |request|
      test.instance_variable_get(:@requests) << request
      test.instance_variable_get(:@response)
    end
    Net::HTTP.define_singleton_method(:start) { |*, **, &block| block.call(http) }
  end

  def stub_password(password)
    credentials = Rails.application.credentials
    credentials.singleton_class.remove_method(:dig) if credentials.singleton_methods.include?(:dig)
    credentials.define_singleton_method(:dig) { |*keys| (keys == [:nextcloud, :password]) ? password : super(*keys) }
  end
end
