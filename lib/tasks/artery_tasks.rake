# frozen_string_literal: true

namespace :artery do
  desc 'Print the nats.conf user entry with the subjects this service needs, ' \
       'optionally naming the variable of its password hash and the user'
  task :permissions, %i[password_variable user] => %w[artery:permissions:generating environment] do |_task, args|
    Artery::Permissions.generate do |permissions|
      puts permissions.to_nats_user(password_variable: args[:password_variable], user: args[:user])
    end
  end

  namespace :permissions do
    # Before :environment, so the strict fake backend checks nothing while the application boots.
    task :generating do
      Artery::Permissions.generating!
    end

    desc 'Write the subjects this service needs to the permissions file read by the strict fake backend'
    task dump: %i[generating environment] do
      Artery::Permissions.generate { |permissions| File.write(Artery::Permissions.file, permissions.dump) }
    end

    desc 'Fail when the permissions file differs from the subjects this service needs'
    task check: %i[generating environment] do
      file = Artery::Permissions.file
      written = file.exist? ? file.read : ''
      diff = Artery::Permissions.generate { |permissions| permissions.dump == written ? [] : permissions.diff(written) }
      abort "#{file} is out of date, run rake artery:permissions:dump:\n#{diff.join("\n")}" if diff.any?
    end
  end
end
