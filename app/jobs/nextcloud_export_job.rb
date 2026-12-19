require "net/http"

# Uploads last week's readings of each meter as CSV to Nextcloud via WebDAV.
# Replaces db2cloud.py from the old stromzaehler VM; file names and the CSV
# format must stay exactly as that script wrote them.
class NextcloudExportJob < ApplicationJob
  WEBDAV_URL = "https://cloud.kerk-loh.de/remote.php/dav/files/stromzaehler/Stromzaehler/"
  USER = "stromzaehler"
  # File name suffix => meter, in upload order.
  METERS = {"Solar" => :solar, "Haus" => :house}.freeze

  def perform
    day = Time.now.utc.to_date - 7
    monday = day.beginning_of_week(:monday)
    # Not Date#beginning_of_day: that would use config.time_zone (Europe/Berlin).
    from = Time.utc(monday.year, monday.month, monday.day)

    METERS.each do |name, meter|
      # Calendar year, but ISO week without padding, like db2cloud.py.
      upload("#{day.year}#{day.cweek}#{name}.csv", csv(meter, from...from + 7.days))
    end
  end

  private

  def csv(meter, range)
    ElectricityMeterReading.where(meter:, time: range).order(:id)
      .pluck(:reading, :current_power, :time)
      .map do |reading, current_power, time|
        reading = format("%.4f", reading) if reading
        # `time` is the raw meter time, stored as UTC.
        "#{reading},#{current_power},\"#{time.utc.strftime("%F %T")}\"\n"
      end
      .join
  end

  def upload(filename, body)
    uri = URI.join(WEBDAV_URL, filename)
    request = Net::HTTP::Put.new(uri, "Content-Type" => "text/csv")
    request.basic_auth(USER, Rails.application.credentials.dig(:nextcloud, :password) || raise("credentials nextcloud.password missing"))
    request.body = body

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(request) }
    raise "Upload of #{filename} failed: #{response.code} #{response.message}" unless response.is_a?(Net::HTTPSuccess)

    Rails.logger.info("Uploaded #{filename} to Nextcloud (#{body.lines.count} rows)")
  end
end
