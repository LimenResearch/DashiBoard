module QueueManager

export AbstractJobQueue, ChannelJobQueue, RemoteJobQueue

export queue_job!, job_channel, notification_channel, start_worker

using Distributed: Distributed, RemoteChannel

include("queue.jl")
include("channel_queue.jl")
include("remote_queue.jl")

end
