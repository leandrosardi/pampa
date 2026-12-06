require 'pampa'

# One local node with one worker.
BlackStack::Pampa.add_nodes([
  {
    :name => 'local',
    :ip => '127.0.0.1',
    :ssh_username => 'leandro',
    :ssh_port => 22,
    :ssh_password => 'not-used-in-this-demo',
    :max_workers => 1,
  },
])

# Demo job that marks odd/even numbers.
BlackStack::Pampa.add_job({
  :name => 'search_odd_numbers',
  :filter_worker_id => /.*/,
  :max_assigned_workers => 1,
  :max_pending_tasks => 50,
  :queue_size => 10,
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
  :processing_function => Proc.new do |task, _l, _job, _worker, *_args|
    is_odd = task[:value] % 2 != 0
    DB[:numbers].where(:value => task[:value]).update(:is_odd => is_odd)
  end,
})

BlackStack::PostgreSQL::set_db_params({
  :db_url => '127.0.0.1',
  :db_port => 5432,
  :db_name => 'pampa_demo',
  :db_user => 'pampa',
  :db_password => 'pampa',
  :db_sslmode => 'disable',
})
