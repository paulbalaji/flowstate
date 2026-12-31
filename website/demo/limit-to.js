// Limit to on a real gradient. The page shows a still picture. When the section comes near the screen this swaps it for a
// canvas and adds the controls. Scripts/limit_demo.zig draws, compiled to WebAssembly from the code that limits masks in
// the app. If anything fails, the still picture stays.
const WIDTH = 1200, HEIGHT = 800
// The gradient fades from the first to the second share of the height.
const GRADIENT = [.2, .72]
// Where the samples are taken at the start, each as a drag from one point to another.
const SKY = [[.3, .08, .45, .08], [.85, .3, .9, .35], [.97, .5, .97, .55], [.05, .05, .1, .05]]
const CONTROLS = `
  <form class="controls">
    <fieldset class="bar"><legend>Limit to</legend><span aria-hidden="true">Limit to</span>
      <label><input type="radio" name="limit" value="0">Off</label>
      <label><input type="radio" name="limit" value="1">Brightness</label>
      <label><input type="radio" name="limit" value="2" checked>Colour</label>
    </fieldset>
    <div class="either">
      <div data-for="1">
        <label><span>From</span><input type="range" name="low" value="40"><output></output></label>
        <label><span>To</span><input type="range" name="high" value="100"><output></output></label>
      </div>
      <div data-for="2">
        <p class="picks"></p>
        <label><span>Width</span><input type="range" name="width" value="40"><output></output></label>
      </div>
    </div>
    <label><span>Exposure</span><input type="range" name="exposure" min="-3" max="0" step="0.05" value="-2"><output></output></label>
    <p class="ends"><label><input type="checkbox" name="overlay">Show overlay</label><button type="reset">Reset</button></p>
    <p class="hint" role="status"></p>
  </form>`
const HINTS = [
  'The whole gradient gets darker, and the sunlit rock with it.',
  'Raise From to leave out the dark rock. The sunlit rock is nearly as bright as the sky, so some of it still gets darker.',
  'Click or drag on the photo to add a colour. Click a sample to remove it.',
]
const REST = 'At Exposure 0 the photo stays as it is. Lower Exposure, or tick Show overlay to see the mask.'

async function start(demo) {
  const [reply, photo] = await Promise.all([fetch('/demo/limit-to.wasm'), load('/photos/limit-demo-original.jpg')])
  if (!reply.ok) throw new Error(reply.statusText)
  const { instance: { exports: zig } } = await WebAssembly.instantiate(await reply.arrayBuffer())
  const canvas = Object.assign(document.createElement('canvas'), { width: WIDTH, height: HEIGHT })
  const context = canvas.getContext('2d', { willReadFrequently: true })
  context.drawImage(photo, 0, 0, WIDTH, HEIGHT)
  new Uint8Array(zig.memory.buffer, zig.input(), WIDTH * HEIGHT * 4).set(context.getImageData(0, 0, WIDTH, HEIGHT).data)
  zig.prepare()

  const panel = demo.querySelector('.panel'), stage = demo.querySelector('.stage')
  panel.querySelector('.still').outerHTML = CONTROLS
  const form = panel.querySelector('form'), { limit, low, high, width, exposure, overlay } = form.elements
  const swatches = form.querySelector('.picks'), hint = form.querySelector('.hint')
  hint.dataset.longest = HINTS[1]
  hint.id = 'limit-hint'
  const point = stage.appendChild(Object.assign(document.createElement('span'), { className: 'point', hidden: true }))
  let picks, drag, at = [.5, .15], waiting

  function sample([x, y, u, v]) {
    const address = zig.sample(x, y, u, v)
    return address && Array.from(new Float32Array(zig.memory.buffer, address, 3))
  }
  function draw() {
    waiting = undefined
    zig.clear()
    for (const pick of picks) zig.add(...pick)
    const address = zig.draw(+limit.value, +low.value, +high.value, +width.value, ...GRADIENT, +exposure.value, overlay.checked)
    if (address) context.putImageData(new ImageData(new Uint8ClampedArray(zig.memory.buffer, address, WIDTH * HEIGHT * 4), WIDTH, HEIGHT), 0, 0)
  }
  function show() {
    const mode = +limit.value, colour = mode === 2
    for (const part of form.querySelectorAll('[data-for]')) part.classList.toggle('off', +part.dataset.for !== mode)
    for (const slider of form.querySelectorAll('[type=range]')) {
      const value = slider === exposure ? (+slider.value).toFixed(2).replace('-', '−') : slider.value
      slider.nextElementSibling.value = value
      slider.setAttribute('aria-valuetext', value)
      slider.style.setProperty('--at', (slider.value - slider.min) / (slider.max - slider.min))
    }
    swatches.replaceChildren(...picks.map((pick, i) => {
      const rgb = pick.map(Math.round).join(' ')
      const swatch = Object.assign(document.createElement('button'), { type: 'button', title: 'Remove this sample' })
      swatch.style.background = `rgb(${rgb})`
      swatch.setAttribute('aria-label', `Remove sample ${i + 1}, RGB ${rgb}`)
      swatch.onclick = () => {
        picks.splice(i, 1)
        show()
        ;(swatches.children[i] || swatches.lastElementChild || width).focus()
      }
      return swatch
    }), `${picks.length} of 5`)
    // Colour takes samples from the photo, so only then can the keyboard reach it.
    canvas.tabIndex = colour ? 0 : -1
    demo.classList.toggle('picking', colour)
    if (!colour) point.hidden = true
    hint.textContent = colour && picks.length === 5 ? 'That’s all five. Click a sample to remove it.' : colour || +exposure.value ? HINTS[mode] : REST
    waiting ??= requestAnimationFrame(draw)
  }
  function pick(from, to) {
    const rgb = picks.length < 5 && sample([...from, ...to])
    if (rgb) picks.push(rgb)
    show()
  }
  function move(place) {
    at = place.map(share => Math.max(0, Math.min(1, share)))
    point.style.left = `${100 * at[0]}%`
    point.style.top = `${100 * at[1]}%`
    point.hidden = false
  }
  const place = event => {
    const frame = canvas.getBoundingClientRect()
    return [(event.clientX - frame.left) / frame.width, (event.clientY - frame.top) / frame.height]
  }
  const stop = () => {
    drag = undefined
    point.hidden = true
  }
  canvas.onpointerdown = event => {
    if (+limit.value !== 2 || !event.isPrimary || event.button) return
    canvas.setPointerCapture(event.pointerId)
    move(place(event))
    drag = at
  }
  canvas.onpointermove = event => drag && move(place(event))
  canvas.onpointerup = event => {
    if (!drag) return
    move(place(event))
    pick(drag, at)
    stop()
  }
  canvas.onpointercancel = canvas.onblur = stop
  canvas.onfocus = () => canvas.matches(':focus-visible') && move(at)
  canvas.onkeydown = event => {
    const by = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[event.key]
    if (by) {
      event.preventDefault()
      const step = event.shiftKey ? .05 : .01
      move([at[0] + by[0] * step, at[1] + by[1] * step * WIDTH / HEIGHT])
    } else if (event.key === 'Enter') pick(at, at)
    else if (event.key === 'Escape') stop()
  }
  form.onsubmit = event => event.preventDefault()
  form.oninput = event => {
    // The two ends push each other along.
    if (event.target === low && +low.value > +high.value) high.value = low.value
    if (event.target === high && +high.value < +low.value) low.value = high.value
    show()
  }
  form.onreset = () => {
    picks = SKY.map(sample)
    // The controls have their first values again right after this event.
    setTimeout(show)
  }
  picks = SKY.map(sample)
  canvas.setAttribute('role', 'application')
  canvas.setAttribute('aria-describedby', hint.id)
  canvas.setAttribute('aria-label', 'Golden Valley with a gradient over the sky. In Colour, move with the arrow keys and press Return to add a sample.')
  show()
  cancelAnimationFrame(waiting)
  draw()
  stage.querySelector('picture').replaceWith(canvas)
  demo.classList.add('live')
}

async function load(address) {
  const photo = new Image()
  photo.src = address
  await photo.decode()
  return photo
}

const demo = document.querySelector('.demo')
if (demo && window.WebAssembly) {
  new IntersectionObserver(([entry], observer) => {
    if (!entry.isIntersecting) return
    observer.disconnect()
    start(demo).catch(error => {
      demo.querySelector('.still')?.style.setProperty('min-height', 0)
      console.warn('The demo stays a picture.', error)
    })
  }, { rootMargin: '600px' }).observe(demo)
}
