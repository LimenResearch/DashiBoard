function start_rpc_worker(
        job_queue::QueueManager.AbstractJobQueue,
        m::Module,
        workspace::AbstractString,
        config::WorkspaceConfig = read_workspace_file(workspace);
        store::Maybe{AbstractStore} = nothing,
        registry::Maybe{AbstractRegistry} = nothing
    )

    handlers, _, scope = get_handlers(m, workspace, config; store, registry)
    start_worker(job_queue) do req, _
        # TODO: ensure this cannot throw
        return DashiBase.apply_handlers(handlers, req; scope)
    end
    return
end

struct QueuedHandler{T, Q <: AbstractJobQueue}
    handler::T
    queue::Q
end

function DashiBase.unsafe_validate_method(q::QueuedHandler, req::DashiBase.JSONRequest)
    thunk = DashiBase.unsafe_validate_method(q.handler, req)
    queue_job!(q.queue, req)
    return Returns(DashiBase.probe(thunk))
end

function queued_handlers(handlers::AbstractDict, job_queue::AbstractJobQueue)
    return map_into(Fix2(QueuedHandler, job_queue), StringDict, handlers)
end
