import Foundation

extension PluginFiles {
    /// OpenCode 1.18.29+ loads server(), while OpenCode 2 calls setup().
    /// A pending request is rechecked before a user decision is forwarded.
    static let openCodeV2 = #"""
    async function setup(ctx) {
      const controller = new AbortController()
      const active = new Set()
      const requests = new Set()
      const replies = new Map()
      const directory = ctx.location?.directory || process.cwd()
      const report = (kind,id,fields,requestID) => send(kind,id,{cwd:directory,...fields},requestID)
      const owner = key => { requests.add(key); return key }
      const release = key => { requests.delete(key); cancel(key) }
      const permission = async (sessionID, data) => {
        const requestID = data.requestID || data.id || data.request?.id
        const request = requestID && ctx.permission?.get
          ? await ctx.permission.get({sessionID,requestID}).catch(() => null) : null
        if (controller.signal.aborted) return
        const info = request || data.request || data
        const fields = {tool_name:info.action || info.permission || 'Permission',
          tool_input:{resources:info.resources || info.patterns,details:info.metadata}}
        const key = owner('p:'+sessionID+':'+requestID)
        try {
          const reply = await report('PermissionRequest',sessionID,fields,request && ctx.permission?.reply ? key : '')
          if (controller.signal.aborted || !requests.has(key) || !['allow','deny'].includes(reply.action)) return
          const stillWaiting = await ctx.permission.get({sessionID,requestID})
          if (!stillWaiting || controller.signal.aborted || !requests.has(key)) return
          await ctx.permission.reply({sessionID,requestID,decision:reply.action === 'allow' ? 'once' : 'reject'})
        } finally { release(key) }
      }
      const form = async (sessionID, data) => {
        const formID = data.formID || data.id || data.form?.id
        const api = ctx.session?.form
        const current = formID && api?.get ? await api.get({sessionID,formID}).catch(() => null) : null
        if (controller.signal.aborted) return
        const shape = current?.form || current || data.form || data
        const fields = Array.isArray(shape.fields) ? shape.fields : []
        const canReply = current && api?.reply && fields.length && fields.every(f =>
          f.key && !f.secret && !/password|secret|token|api.?key/i.test(f.key) && ['string','boolean'].includes(f.type))
        const questions = canReply ? fields.map(f => ({id:f.key,header:shape.title,
          question:f.label || f.title || f.key,options:f.type === 'boolean' ? ['true','false'] : [],custom:f.type !== 'boolean'})) : []
        const key = owner('f:'+sessionID+':'+formID)
        try {
          const reply = await report('Question',sessionID,{tool_name:'Form',message:shape.title,tool_input:{questions}},canReply ? key : '')
          if (controller.signal.aborted || !requests.has(key) || reply.action !== 'answer') return
          const answer = Object.create(null)
          for (const f of fields) {
            const value = reply.answers?.[f.key]?.[0]
            if (typeof value !== 'string') return
            answer[f.key] = f.type === 'boolean' ? value === 'true' : value
          }
          if (!await api.get({sessionID,formID}) || controller.signal.aborted || !requests.has(key)) return
          await api.reply({sessionID,formID,answer})
        } finally { release(key) }
      }
      const stopRequests = id => {
        for (const key of requests) if (!id || key.startsWith('p:'+id+':') || key.startsWith('f:'+id+':')) release(key)
      }
      const handle = async event => {
        const data = event.data || event.properties || event
        const info = data.info || data.session || {}
        const id = data.sessionID || event.sessionID || data.request?.sessionID || data.form?.sessionID || info.id
        if (!id || controller.signal.aborted) return
        switch (event.type) {
          case 'session.created':
            await report('SessionStart',id,{cwd:info.directory || directory,parent_session_id:info.parentID}); break
          case 'session.execution.started':
            active.add(id)
            await report('UserPromptSubmit',id,{prompt:textOf(data.prompt || data.input?.content)}); break
          case 'session.tool.called':
            await report('PreToolUse',id,{tool_name:data.tool || data.name,tool_input:data.input}); break
          case 'session.tool.success':
          case 'session.tool.failed':
            await report(event.type.endsWith('failed')?'PostToolUseFailure':'PostToolUse',id,{tool_name:data.tool || data.name}); break
          case 'session.text.ended': replies.set(id,textOf(data.text || data.content)); break
          case 'permission.asked': void permission(id,data).catch(() => {}); break
          case 'form.created': void form(id,data).catch(() => {}); break
          case 'permission.replied':
            release('p:'+id+':'+(data.requestID || data.id)); await report('PermissionResult',id,{}); break
          case 'form.cancelled':
          case 'form.replied':
            release('f:'+id+':'+(data.formID || data.id)); await report('PermissionResult',id,{}); break
          case 'session.idle':
          case 'session.execution.succeeded':
          case 'session.execution.failed':
          case 'session.execution.interrupted':
            if (!active.has(id) && event.type === 'session.idle') break
            stopRequests(id)
            await report(event.type.endsWith('failed')?'StopFailure':event.type.endsWith('interrupted')?'Interrupt':'Stop',
              id,{last_assistant_message:replies.get(id)})
            active.delete(id); replies.delete(id); break
          case 'session.deleted':
          case 'session.archived':
            stopRequests(id); active.delete(id); replies.delete(id)
            await report('SessionEnd',id,{}); break
        }
      }
      void (async () => {
        for await (const event of ctx.event.subscribe({signal:controller.signal})) {
          if (controller.signal.aborted) return
          await handle(event)
        }
      })().catch(() => {})
      return () => { controller.abort(); stopRequests(); active.clear(); replies.clear() }
    }
    export default {id:'island',setup,server:island}
    """#
}
