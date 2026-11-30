# frozen_string_literal: true

namespace :artery do
  # The permissions of the loaded application. The strict fake backend is turned off first: it would read the
  # file these tasks write, also when a load hook makes a request.
  permissions = lambda do
    ENV.delete('ARTERY_STRICT_PERMISSIONS')
    Artery.backend_config[:strict_permissions] = false
    Artery::Permissions.load_application
    Artery::Permissions.new
  end

  desc 'Print the nats.conf user entry with the subjects this service needs, ' \
       'optionally naming the variable of its password hash and the user'
  task :permissions, %i[password_variable user] => :environment do |_task, args|
    puts permissions.call.to_nats_user(password_variable: args[:password_variable], user: args[:user])
  end

  namespace :permissions do
    desc 'Write the subjects this service needs to the permissions file read by the strict fake backend'
    task dump: :environment do
      File.write(Artery::Permissions.file, permissions.call.dump)
    end

    desc 'Fail when the permissions file differs from the subjects this service needs'
    task check: :environment do
      current = permissions.call
      file = Artery::Permissions.file
      written = file.exist? ? file.read : ''
      next if written == current.dump

      abort "#{file} is out of date, run rake artery:permissions:dump:\n#{current.diff(written).join("\n")}"
    end
  end
end
