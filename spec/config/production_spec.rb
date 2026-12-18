# frozen_string_literal: true

require 'rails_helper'
require 'open3'
require 'rbconfig'

RSpec.describe 'Production route URL defaults' do
  it 'generates HTTPS URLs and preserves HTTP health checks' do
    # Boot production without connecting to a real database; mailers use their own host setting.
    env = {
      'RAILS_ENV' => 'production',
      'RACK_ENV' => 'production',
      'DATABASE_URL' => 'nulldb://nohost',
      'DMPROADMAP_HOST' => 'example.com',
      'MAILER_DEFAULT_HOST' => 'mail.example.com',
      'SECRET_KEY_BASE_DUMMY' => '1'
    }
    # A separate boot lets Rails initialize force_ssl and its URL protocol defaults.
    output, errors, status = Open3.capture3(
      env, RbConfig.ruby, Rails.root.join('bin/rails').to_s, 'runner',
      'puts "route: #{Rails.application.routes.url_helpers.plans_url}"; ' \
      'puts "mailer: #{UserMailer.new.plans_url}"; ' \
      'puts "secure cookie: #{Rails.application.config.session_options[:secure]}"; ' \
      'request = Rack::MockRequest.new(Rails.application); ' \
      'puts "health: #{request.get("/up", "HTTP_HOST" => "example.com").status}"; ' \
      'response = request.get("/plans", "HTTP_HOST" => "example.com"); ' \
      'puts "redirect: #{response.status} #{response["location"]}"',
      chdir: Rails.root.to_s
    )

    expect(status).to be_success, "Production boot failed:\n#{errors}"
    aggregate_failures do
      expect(output.lines.map(&:strip)).to include('route: https://example.com/plans')
      expect(output.lines.map(&:strip)).to include('mailer: https://mail.example.com/plans')
      expect(output.lines.map(&:strip)).to include('secure cookie: true')
      expect(output.lines.map(&:strip)).to include('health: 200')
      expect(output.lines.map(&:strip)).to include('redirect: 301 https://example.com/plans')
    end
  end
end
