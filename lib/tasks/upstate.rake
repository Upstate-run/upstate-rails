# frozen_string_literal: true

namespace :upstate do
  # Runs before the app loads, so the reporter never starts a thread or sends anything during a check.
  desc "Check the Upstate app-health reporter locally (read-only; prints no token)"
  task :quiet do
    Upstate::Rails.verifying!
  end

  task verify: [:quiet, :environment] do
    report = Upstate::Rails::Verify.call
    puts Upstate::Rails::Verify.render(report)
    exit(1) unless report[:ok]
  end
end
