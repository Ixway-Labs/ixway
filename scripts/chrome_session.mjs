export async function connectChrome(debuggerPort) {
  const targets = await (await fetch("http://127.0.0.1:" + debuggerPort + "/json/list")).json()
  const socket = new WebSocket(targets.find(target => target.type === "page").webSocketDebuggerUrl)
  await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject })
  let id = 0
  function command(method, params = {}) {
    const current = ++id
    return new Promise((resolve, reject) => {
      const receive = ({data}) => {
        const message = JSON.parse(data)
        if (message.id !== current) return
        clearTimeout(timer)
        socket.removeEventListener("message", receive)
        if (message.error) reject(new Error(message.error.message))
        else resolve(message.result)
      }
      const timer = setTimeout(() => {
        socket.removeEventListener("message", receive)
        reject(new Error("Chrome timed out in " + method))
      }, 10000)
      socket.addEventListener("message", receive)
      socket.send(JSON.stringify({id: current, method, params}))
    })
  }
  async function evaluate(expression) {
    const response = await command("Runtime.evaluate", {expression, returnByValue: true})
    if (response.exceptionDetails) throw new Error(response.exceptionDetails.text)
    return response.result.value
  }
  return {command, evaluate, close: () => socket.close()}
}
