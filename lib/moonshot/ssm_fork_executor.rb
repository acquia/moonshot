# frozen_string_literal: true

require 'aws-sdk-ssm'

module Moonshot
  # Execute commands on EC2 instances using AWS Systems Manager
  class SSMForkExecutor
    Result = Struct.new(:output, :exitstatus)

    DOCUMENT_NAME = 'AWS-RunShellScript'
    COMMAND_TIMEOUT_SECONDS = 600
    POLL_INTERVAL_SECONDS = 1
    MAX_POLL_ATTEMPTS = 60
    TERMINAL_STATUSES = %w[Success Failed Cancelled TimedOut].freeze
    FAILURE_EXIT_CODE = 1
    UNKNOWN_RESPONSE_CODE = -1

    def initialize
      @ssm_client = Aws::SSM::Client.new
    end

    def run(command, instance_id)
      command_id = send_command(command, instance_id)
      invocation = wait_for_command_completion(command_id, instance_id)
      exit_code = exit_code_for(invocation)

      Result.new(output_for(invocation, exit_code), exit_code)
    rescue Aws::SSM::Errors::ServiceError => e
      Result.new("SSM Error: #{e.class.name.split('::').last}: #{e.message}", FAILURE_EXIT_CODE)
    end

    private

    def send_command(command, instance_id)
      response = @ssm_client.send_command(
        instance_ids: [instance_id],
        document_name: DOCUMENT_NAME,
        parameters: { 'commands' => [command] },
        timeout_seconds: COMMAND_TIMEOUT_SECONDS
      )

      response.command.command_id
    end

    # SSM registers a command invocation asynchronously after send_command
    # returns, so polling must wait before the first lookup and treat
    # InvocationDoesNotExist as "not yet visible" rather than a failure.
    def wait_for_command_completion(command_id, instance_id)
      MAX_POLL_ATTEMPTS.times do
        sleep POLL_INTERVAL_SECONDS

        invocation = fetch_invocation(command_id, instance_id)
        return invocation if invocation && TERMINAL_STATUSES.include?(invocation.status)
      end

      raise "SSM command #{command_id} on #{instance_id} did not complete after #{MAX_POLL_ATTEMPTS} attempts"
    end

    def fetch_invocation(command_id, instance_id)
      @ssm_client.get_command_invocation(command_id: command_id, instance_id: instance_id)
    rescue Aws::SSM::Errors::InvocationDoesNotExist
      nil
    end

    def exit_code_for(invocation)
      response_code = invocation.response_code
      return response_code if response_code && response_code != UNKNOWN_RESPONSE_CODE
      return 0 if invocation.status == 'Success'

      FAILURE_EXIT_CODE
    end

    def output_for(invocation, exit_code)
      stdout = invocation.standard_output_content.to_s.chomp
      return stdout if exit_code.zero?

      [stdout, invocation.standard_error_content.to_s.chomp].reject(&:empty?).join("\n")
    end
  end
end
