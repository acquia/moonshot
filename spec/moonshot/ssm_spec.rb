# frozen_string_literal: true

require 'moonshot'

describe 'Moonshot SSM features' do
  let(:ssm_config) { Moonshot::SSMConfig.new }
  let(:instance_id) { 'i-1234567890abcdef0' }
  
  describe 'Moonshot::SSMCommandBuilder' do
    subject { Moonshot::SSMCommandBuilder.new(ssm_config, instance_id) }
    
    it 'builds a command result with instance_id' do
      result = subject.build('echo hello')
      expect(result.cmd).to eq('echo hello')
      expect(result.instance_id).to eq(instance_id)
    end
  end
  
  describe 'Moonshot::SSMForkExecutor' do
    let(:ssm_client) { instance_double(Aws::SSM::Client) }
    let(:command_id) { 'cmd-12345' }
    let(:send_response) { double(command: double(command_id: command_id)) }
    let(:invocation_does_not_exist) do
      Aws::SSM::Errors::InvocationDoesNotExist.new(nil, 'Invocation does not exist')
    end

    subject { Moonshot::SSMForkExecutor.new }

    def invocation(status:, response_code:, stdout: '', stderr: '')
      double(
        status: status,
        response_code: response_code,
        standard_output_content: stdout,
        standard_error_content: stderr
      )
    end

    before do
      allow(Aws::SSM::Client).to receive(:new).and_return(ssm_client)
      allow(subject).to receive(:sleep)
    end

    it 'executes a command via SSM and returns output' do
      expect(ssm_client).to receive(:send_command).with(
        instance_ids: [instance_id],
        document_name: 'AWS-RunShellScript',
        parameters: { 'commands' => ['echo hello'] },
        timeout_seconds: 600
      ).and_return(send_response)

      expect(ssm_client).to receive(:get_command_invocation).with(
        command_id: command_id,
        instance_id: instance_id
      ).once.and_return(invocation(status: 'Success', response_code: 0, stdout: "command output\n"))

      result = subject.run('echo hello', instance_id)

      expect(result.output).to eq('command output')
      expect(result.exitstatus).to eq(0)
    end

    it 'waits before the first invocation lookup' do
      allow(ssm_client).to receive(:send_command).and_return(send_response)

      expect(subject).to receive(:sleep).ordered
      expect(ssm_client).to receive(:get_command_invocation).ordered
        .and_return(invocation(status: 'Success', response_code: 0))

      subject.run('echo hello', instance_id)
    end

    it 'keeps polling while the invocation is not yet registered or still running' do
      allow(ssm_client).to receive(:send_command).and_return(send_response)

      responses = [
        -> { raise invocation_does_not_exist },
        -> { invocation(status: 'Pending', response_code: -1) },
        -> { invocation(status: 'InProgress', response_code: -1) },
        -> { invocation(status: 'Success', response_code: 0, stdout: 'ok') }
      ]
      expect(ssm_client).to receive(:get_command_invocation).exactly(4).times { responses.shift.call }

      result = subject.run('echo ok', instance_id)

      expect(result.output).to eq('ok')
      expect(result.exitstatus).to eq(0)
    end

    it 'returns the remote exit code with stdout and stderr when the command fails' do
      allow(ssm_client).to receive(:send_command).and_return(send_response)
      allow(ssm_client).to receive(:get_command_invocation)
        .and_return(invocation(status: 'Failed', response_code: 2, stdout: 'partial', stderr: "boom\n"))

      result = subject.run('failing command', instance_id)

      expect(result.output).to eq("partial\nboom")
      expect(result.exitstatus).to eq(2)
    end

    it 'maps a terminal status without a response code to a failure exit code' do
      allow(ssm_client).to receive(:send_command).and_return(send_response)
      allow(ssm_client).to receive(:get_command_invocation)
        .and_return(invocation(status: 'TimedOut', response_code: -1))

      expect(subject.run('sleep 9999', instance_id).exitstatus).to eq(1)
    end

    it 'surfaces SSM service errors in the output' do
      allow(ssm_client).to receive(:send_command)
        .and_raise(Aws::SSM::Errors::InvalidInstanceId.new(nil, 'Instances not in a valid state'))

      result = subject.run('echo hello', instance_id)

      expect(result.output).to eq('SSM Error: InvalidInstanceId: Instances not in a valid state')
      expect(result.exitstatus).to eq(1)
    end

    it 'raises when the command never reaches a terminal status' do
      allow(ssm_client).to receive(:send_command).and_return(send_response)
      allow(ssm_client).to receive(:get_command_invocation)
        .and_return(invocation(status: 'InProgress', response_code: -1))

      expect { subject.run('sleep 9999', instance_id) }.to raise_error(RuntimeError, /did not complete/)
    end
  end

  describe 'connection_method configuration' do
    it 'defaults to SSM' do
      config = Moonshot::ControllerConfig.new
      expect(config.connection_method).to eq(:ssm)
    end
    
    it 'can be set to SSH' do
      config = Moonshot::ControllerConfig.new
      config.connection_method = :ssh
      expect(config.connection_method).to eq(:ssh)
    end
  end
end
