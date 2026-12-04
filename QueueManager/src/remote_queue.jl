"""
    RemoteJobQueue(pid::Integer; size = Inf)

An [`AbstractJobQueue`](@ref) for a single dedicated worker *process*: `jobs` and
`notifications` are `Distributed.RemoteChannel`s whose storage lives on Julia process `pid`,
which must already be a connected worker (e.g. added with `Distributed.addprocs`).

Any process that can see `pid` can [`queue_job!`](@ref); operations on a `RemoteChannel` from its
own owning process are local, so running [`start_worker`](@ref) on `pid` itself — the intended
use — costs no network round trip per job, only `queue_job!` and the eventual notification do.

Unlike [`ChannelJobQueue`](@ref), whatever is queued and whatever `run_job` returns must be
serializable: both cross the process boundary between whoever calls `queue_job!` and `pid`.
"""
struct RemoteJobQueue <: AbstractJobQueue
    jobs::RemoteChannel{Channel{Any}}
    notifications::RemoteChannel{Channel{Any}}
end

function RemoteJobQueue(pid::Integer; size = Inf)
    jobs = RemoteChannel(() -> Channel{Any}(size), pid)
    notifications = RemoteChannel(() -> Channel{Any}(size), pid)
    return RemoteJobQueue(jobs, notifications)
end

queue_job!(queue::RemoteJobQueue, job) = put!(queue.jobs, job)

job_channel(queue::RemoteJobQueue) = queue.jobs

notification_channel(queue::RemoteJobQueue) = queue.notifications

"""
    Base.close(queue::RemoteJobQueue)

Close the underlying job and notification `RemoteChannel`s. This causes any
[`start_worker`](@ref) loop running on `queue` to finish once it has drained pending jobs.
"""
function Base.close(queue::RemoteJobQueue)
    close(queue.jobs)
    close(queue.notifications)
    return
end
