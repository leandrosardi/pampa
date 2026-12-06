require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'timeout'

class DispatcherWorkerE2ETest < Minitest::Test
  ROOT = File.expand_path('../..', __dir__)
  TMP_DIR = File.join(ROOT, 'test', 'tmp')

  DB_HOST = '127.0.0.1'
  DB_PORT = '5432'
  DB_ROLE = 'pampa'
  DB_PASSWORD = 'pampa'

  def setup
    ensure_required_commands

    FileUtils.mkdir_p(TMP_DIR)
    @db_name = "pampa_test_#{Time.now.to_i}_#{SecureRandom.hex(3)}"
    @pids = []
    @log_files = []

    create_database
    create_schema
  end

  def teardown
    stop_processes
    drop_database
    cleanup_tmp_files
  end

  def test_single_job_odd_even_processing
    seed_numbers(120)
    config_path = write_config(single_job: true)

    start_dispatcher_and_worker(config_path)

    wait_until('all odd-check tasks completed', timeout_seconds: 45) do
      count('SELECT COUNT(*) FROM numbers WHERE odd_checking_success IS TRUE') == 120
    end

    assert_equal 120, count('SELECT COUNT(*) FROM numbers WHERE odd_checking_success IS TRUE')
    assert_equal 120, count('SELECT COUNT(*) FROM numbers WHERE is_odd = ((value % 2) = 1)')
    assert_equal 0, count('SELECT COUNT(*) FROM numbers WHERE odd_checking_error_description IS NOT NULL')
  end

  def test_two_jobs_pipeline_submit_only_odd_numbers
    seed_numbers(150)
    config_path = write_config(single_job: false)

    start_dispatcher_and_worker(config_path)

    wait_until('all odd-check tasks completed', timeout_seconds: 60) do
      count('SELECT COUNT(*) FROM numbers WHERE odd_checking_success IS TRUE') == 150
    end

    wait_until('all odd numbers submitted', timeout_seconds: 60) do
      count('SELECT COUNT(*) FROM numbers WHERE submit_success IS TRUE') == 75
    end

    assert_equal 75, count('SELECT COUNT(*) FROM numbers WHERE submit_success IS TRUE')
    assert_equal 75, count('SELECT COUNT(*) FROM numbers WHERE is_submitted IS TRUE AND (value % 2) = 1')
    assert_equal 0, count('SELECT COUNT(*) FROM numbers WHERE is_submitted IS TRUE AND (value % 2) = 0')
    assert_equal 0, count('SELECT COUNT(*) FROM numbers WHERE submit_error_description IS NOT NULL')
  end

  private

  def ensure_required_commands
    %w[psql createdb dropdb ruby].each do |command|
      next if system("command -v #{command} >/dev/null 2>&1")

      skip("Missing required command: #{command}")
    end
  end

  def create_database
    run_command("createdb #{@db_name} -O #{DB_ROLE}")
  end

  def drop_database
    return if @db_name.nil? || @db_name.empty?

    run_command(
      "psql -d postgres -v ON_ERROR_STOP=1 -c \"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='#{@db_name}' AND pid <> pg_backend_pid();\"",
      allow_failure: true
    )

    run_command("dropdb --if-exists #{@db_name}", allow_failure: true)
  end

  def create_schema
    run_sql(<<~SQL)
      CREATE TABLE IF NOT EXISTS numbers (
        value BIGINT NOT NULL PRIMARY KEY,

        odd_checking_reservation_id VARCHAR(500) NULL,
        odd_checking_reservation_time TIMESTAMP NULL,
        odd_checking_reservation_times INT NULL,
        odd_checking_start_time TIMESTAMP NULL,
        odd_checking_end_time TIMESTAMP NULL,
        odd_checking_success BOOLEAN NULL,
        odd_checking_error_description TEXT NULL,

        submit_reservation_id VARCHAR(500) NULL,
        submit_reservation_time TIMESTAMP NULL,
        submit_reservation_times INT NULL,
        submit_start_time TIMESTAMP NULL,
        submit_end_time TIMESTAMP NULL,
        submit_success BOOLEAN NULL,
        submit_error_description TEXT NULL,

        is_odd BOOLEAN NULL,
        is_submitted BOOLEAN NULL
      );
    SQL
  end

  def seed_numbers(total)
    run_sql('TRUNCATE TABLE numbers;')
    run_sql("INSERT INTO numbers(value) SELECT generate_series(1, #{total});")
  end

  def write_config(single_job:)
    path = File.join(TMP_DIR, "config_#{@db_name}_#{single_job ? 'single' : 'pipeline'}.rb")

    worker_proc = <<~RUBY
      Proc.new do |task, _l, _job, _worker, *_args|
        is_odd = task[:value] % 2 != 0
        DB[:numbers].where(:value => task[:value]).update(:is_odd => is_odd)
      end
    RUBY

    submit_proc = <<~RUBY
      Proc.new do |task, _l, _job, _worker, *_args|
        DB[:numbers].where(:value => task[:value]).update(:is_submitted => true)
      end
    RUBY

    content = <<~RUBY
      require 'pampa'

      BlackStack::Pampa.add_nodes([
        {
          :name => 'local',
          :ip => '127.0.0.1',
          :ssh_username => 'test',
          :ssh_port => 22,
          :ssh_password => 'test',
          :max_workers => 1,
        },
      ])

      BlackStack::Pampa.add_job({
        :name => 'search_odd_numbers',
        :filter_worker_id => /.*/,
        :max_assigned_workers => 1,
        :max_pending_tasks => 20,
        :queue_size => 15,
        :max_job_duration_minutes => 15,
        :max_try_times => 3,
        :table => :numbers,
        :field_primary_key => :value,
        :field_id => :odd_checking_reservation_id,
        :field_time => :odd_checking_reservation_time,
        :field_times => :odd_checking_reservation_times,
        :field_start_time => :odd_checking_start_time,
        :field_end_time => :odd_checking_end_time,
        :field_success => :odd_checking_success,
        :field_error_description => :odd_checking_error_description,
        :processing_function => #{worker_proc.strip},
      })
    RUBY

    unless single_job
      content << <<~RUBY

        BlackStack::Pampa.add_job({
          :name => 'submit_odd_numbers',
          :filter_worker_id => /.*/,
          :max_assigned_workers => 1,
          :max_pending_tasks => 10,
          :queue_size => 10,
          :max_job_duration_minutes => 15,
          :max_try_times => 3,
          :table => :numbers,
          :field_primary_key => :value,
          :field_id => :submit_reservation_id,
          :field_time => :submit_reservation_time,
          :field_times => :submit_reservation_times,
          :field_start_time => :submit_start_time,
          :field_end_time => :submit_end_time,
          :field_success => :submit_success,
          :field_error_description => :submit_error_description,
          :processing_function => #{submit_proc.strip},
          :selecting_function => Proc.new do |n, *_args|
            DB[
              "
                SELECT *
                FROM numbers
                WHERE submit_reservation_id IS NULL
                AND submit_end_time IS NULL
                AND COALESCE(submit_reservation_times, 0) < 3
                AND odd_checking_success IS TRUE
                AND COALESCE(is_odd, FALSE) = TRUE
                ORDER BY value ASC
                LIMIT \#{n}
              "
            ].all
          end,
        })
      RUBY
    end

    content << <<~RUBY

      BlackStack::PostgreSQL::set_db_params({
        :db_url => '#{DB_HOST}',
        :db_port => #{DB_PORT},
        :db_name => '#{@db_name}',
        :db_user => '#{DB_ROLE}',
        :db_password => '#{DB_PASSWORD}',
        :db_sslmode => 'disable',
      })
    RUBY

    File.write(path, content)
    path
  end

  def start_dispatcher_and_worker(config_path)
    dispatcher_log = File.join(TMP_DIR, "dispatcher_#{@db_name}.log")
    worker_log = File.join(TMP_DIR, "worker_#{@db_name}.log")
    @log_files.concat([dispatcher_log, worker_log])

    dispatcher_pid = Process.spawn(
      'ruby',
      '-Ilib',
      'examples/dispatcher.rb',
      "config=#{config_path}",
      'delay=0',
      'log=no',
      chdir: ROOT,
      out: dispatcher_log,
      err: dispatcher_log
    )

    worker_pid = Process.spawn(
      'ruby',
      '-Ilib',
      'examples/worker.rb',
      "config=#{config_path}",
      'id=local.1',
      'delay=0',
      'log=no',
      chdir: ROOT,
      out: worker_log,
      err: worker_log
    )

    @pids.concat([dispatcher_pid, worker_pid])
  end

  def stop_processes
    return if @pids.nil?

    @pids.each do |pid|
      begin
        Process.kill('TERM', pid)
      rescue Errno::ESRCH
        next
      end
    end

    @pids.each do |pid|
      begin
        Timeout.timeout(5) { Process.wait(pid) }
      rescue Timeout::Error
        begin
          Process.kill('KILL', pid)
          Process.wait(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end
      rescue Errno::ECHILD
        nil
      end
    end
  end

  def cleanup_tmp_files
    Dir.glob(File.join(TMP_DIR, "*#{@db_name}*"), File::FNM_DOTMATCH).each do |path|
      next if File.directory?(path)

      File.delete(path)
    rescue Errno::ENOENT
      nil
    end
  end

  def wait_until(description, timeout_seconds:)
    started_at = Time.now

    loop do
      return if yield

      detect_early_process_exit

      if Time.now - started_at > timeout_seconds
        flunk("Timeout waiting for #{description}. Logs:\n#{logs_snapshot}")
      end

      sleep 0.3
    end
  end

  def detect_early_process_exit
    @pids.each do |pid|
      waited = Process.waitpid(pid, Process::WNOHANG)
      next if waited.nil?

      status = $CHILD_STATUS
      flunk("Process #{pid} exited early with status #{status.exitstatus}. Logs:\n#{logs_snapshot}")
    rescue Errno::ECHILD
      next
    end
  end

  def logs_snapshot
    @log_files.map do |path|
      content = if File.exist?(path)
                  File.readlines(path).last(80).join
                else
                  '(log file not found)'
                end
      "--- #{path} ---\n#{content}"
    end.join("\n")
  end

  def count(sql)
    query(sql).to_i
  end

  def query(sql)
    command = [
      'psql',
      '-h', DB_HOST,
      '-p', DB_PORT,
      '-U', DB_ROLE,
      '-d', @db_name,
      '-t',
      '-A',
      '-c', sql
    ]

    run_command(command.map { |arg| Shellwords.escape(arg) }.join(' '), env: { 'PGPASSWORD' => DB_PASSWORD }).strip
  end

  def run_sql(sql)
    sql_path = File.join(TMP_DIR, "sql_#{@db_name}_#{SecureRandom.hex(4)}.sql")
    File.write(sql_path, sql)

    command = [
      'psql',
      '-h', DB_HOST,
      '-p', DB_PORT,
      '-U', DB_ROLE,
      '-d', @db_name,
      '-v', 'ON_ERROR_STOP=1',
      '-f', sql_path
    ]

    run_command(command.map { |arg| Shellwords.escape(arg) }.join(' '), env: { 'PGPASSWORD' => DB_PASSWORD })
  ensure
    File.delete(sql_path) if sql_path && File.exist?(sql_path)
  end

  def run_command(command, env: {}, allow_failure: false)
    output, status = Open3.capture2e(env, command, chdir: ROOT)
    return output if allow_failure || status.success?

    raise "Command failed (#{command}):\n#{output}"
  end
end
