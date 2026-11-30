# frozen_string_literal: true

namespace :artery do
  desc 'Print the nats.conf user entry with the subjects this service needs, ' \
       'optionally naming the variable of its password hash and the user'
  task :permissions, %i[password_variable user] => :environment do |_task, args|
    Artery::Permissions.load_application
    puts Artery::Permissions.new.to_nats_user(password_variable: args[:password_variable], user: args[:user])
  end

  namespace :permissions do
    desc 'Write the subjects this service needs to the permissions file read by the strict fake backend'
    task dump: :environment do
      Artery::Permissions.load_application
      File.write(Artery::Permissions.file, Artery::Permissions.new.dump)
    end

    desc 'Fail when the permissions file differs from the subjects this service needs'
    task check: :environment do
      Artery::Permissions.load_application
      file = Artery::Permissions.file
      permissions = Artery::Permissions.new
      written = file.exist? ? file.read : ''
      next if written == permissions.dump

      diff = permissions.diff(written).presence || ['order, duplicates or formatting']
      abort "#{file} is out of date, run rake artery:permissions:dump:\n#{diff.join("\n")}"
    end
  end
end
