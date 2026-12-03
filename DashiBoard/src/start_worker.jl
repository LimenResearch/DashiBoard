function _start_worker(
        job_queue::QueueManager.AbstractJobQueue,
        m::Module,
        workspace::AbstractString,
        config::WorkspaceConfig = read_workspace_file(workspace)
    )

    handlers, _, _, scope = get_handlers(m, workspace, config)
    return start_worker(job -> DashiBase.apply_handlers(handlers, job; scope), job_queue)
end

struct QueuedThunk{T, Q}
    thunk::T
    queue::Q
end

function (q::QueuedThunk)(spec)
    thunk = q.thunk(spec)
    queue_job!(q.queue, spec)
    return DashiBase.probe(thunk)
end
