// Makes the figures of a story playable. They are readable without this file: pictures in a row, lists and tables.
// Scripts/website.py adds it to the pages that need it.
const make = (tag, values = {}, ...inside) => {
  const element = Object.assign(document.createElement(tag), values)
  element.append(...inside)
  return element
}
const labelOf = part => part.querySelector('p').textContent.trim()

// Before and after. A slider holds the position for keys and screen readers, the pointer works anywhere on the picture.
for (const figure of document.querySelectorAll('.compare')) {
  const parts = [...figure.querySelectorAll(':scope > div')]
  if (parts.length !== 2) continue
  const [before, after] = parts.map(labelOf)
  const slider = make('input', { type: 'range', min: 0, max: 100, step: 2, value: 50 })
  slider.setAttribute('aria-label', `How much of “${before}” shows over “${after}”`)
  const both = make('div', { className: 'both' })
  // Above the picture, because on it they would cover what there is to see.
  const names = make('div', { className: 'names' }, ...parts.map(part => part.querySelector('p')))
  figure.prepend(names, both)
  both.append(slider, ...parts)
  const show = share => {
    slider.value = share
    slider.setAttribute('aria-valuetext', `${Math.round(share)}% ${before}`)
    both.style.setProperty('--cut', `${share}%`)
  }
  const follow = event => {
    const box = both.getBoundingClientRect()
    show(Math.min(100, Math.max(0, 100 * (event.clientX - box.left) / box.width)))
  }
  let start, sideways
  slider.addEventListener('input', () => show(+slider.value))
  both.addEventListener('pointerdown', event => {
    if (event.button) return
    both.setPointerCapture(event.pointerId)
    start = event
    // A finger may be about to scroll. It moves the line once it goes sideways.
    sideways = event.pointerType !== 'touch'
    if (sideways) follow(event)
  })
  both.addEventListener('pointermove', event => {
    if (!both.hasPointerCapture(event.pointerId)) return
    const across = Math.abs(event.clientX - start.clientX)
    sideways ||= across > 6 && across > Math.abs(event.clientY - start.clientY)
    if (sideways) follow(event)
  })
  // Focus in pointerdown would be lost again, because the picture itself can't have it.
  both.addEventListener('click', event => {
    follow(event)
    slider.focus({ preventScroll: true })
  })
  // Safari sends no click after a drag.
  both.addEventListener('pointerup', () => sideways && slider.focus({ preventScroll: true }))
  both.addEventListener('dragstart', event => event.preventDefault())
  show(50)
}

// Puts parts on top of each other and returns a function that shows one of them.
function stack(figure, holder, parts) {
  holder.classList.add('stack')
  figure.classList.add('live')
  return chosen => parts.forEach((part, at) => part.classList.toggle('shown', at === chosen))
}

for (const figure of document.querySelectorAll('.walk')) {
  const list = figure.querySelector('ol'), steps = [...list.children]
  const show = stack(figure, list, steps)
  const back = make('button', { type: 'button', textContent: 'Back' }), next = make('button', { type: 'button', textContent: 'Next' })
  const place = make('output')
  const moves = make('div', { className: 'moves' }, back, next, place)
  let at = 0
  const go = to => {
    at = Math.min(steps.length - 1, Math.max(0, to))
    show(at)
    place.textContent = `${at + 1} of ${steps.length}`
    // Not disabled, or the button would lose the focus at either end.
    back.setAttribute('aria-disabled', at === 0)
    next.setAttribute('aria-disabled', at === steps.length - 1)
  }
  // Safari doesn't focus a button that was clicked, and then the arrow keys would do nothing.
  back.addEventListener('click', () => { go(at - 1); back.focus({ preventScroll: true }) })
  next.addEventListener('click', () => { go(at + 1); next.focus({ preventScroll: true }) })
  moves.addEventListener('keydown', event => {
    const to = { ArrowLeft: at - 1, ArrowRight: at + 1, Home: 0, End: steps.length - 1 }[event.key]
    if (to === undefined) return
    event.preventDefault()
    go(to)
  })
  list.setAttribute('aria-live', 'polite')
  list.after(moves)
  go(0)
}

document.querySelectorAll('.toggle').forEach((figure, number) => {
  const parts = [...figure.querySelectorAll(':scope > div')]
  const holder = make('div')
  parts[0].before(holder)
  holder.append(...parts)
  const show = stack(figure, holder, parts)
  const bar = make('fieldset', { className: 'bar' }, make('legend', { textContent: 'Show' }))
  parts.forEach((part, at) => {
    const input = make('input', { type: 'radio', name: `toggle-${number}`, checked: !at })
    input.addEventListener('change', () => { show(at); input.focus({ preventScroll: true }) })
    bar.append(make('label', {}, input, labelOf(part)))
  })
  holder.before(make('div', { className: 'controls' }, bar))
  show(0)
})

// A byte and its row belong together. Pointing shows it. A click, Enter or Space keeps it.
for (const figure of document.querySelectorAll('.bytes')) {
  const cells = [...figure.querySelectorAll('.dump [data-field]')], rows = [...figure.querySelectorAll('tbody tr')]
  figure.classList.add('live')
  let kept = -1
  const show = field => {
    for (const cell of cells) cell.classList.toggle('chosen', +cell.dataset.field === field)
    rows.forEach((row, at) => row.classList.toggle('chosen', at === field))
  }
  const fieldAt = target => {
    const cell = target.closest('[data-field]')
    return cell ? +cell.dataset.field : rows.indexOf(target.closest('tbody tr'))
  }
  figure.addEventListener('pointerover', event => { const field = fieldAt(event.target); show(field < 0 ? kept : field) })
  figure.addEventListener('pointerleave', () => show(kept))
  const keep = field => {
    if (field < 0) return
    kept = kept === field ? -1 : field
    show(kept)
  }
  figure.addEventListener('click', event => keep(fieldAt(event.target)))
  // One stop for Tab, then the arrow keys go from field to field.
  rows.forEach((row, at) => { row.tabIndex = at ? -1 : 0 })
  figure.addEventListener('focusin', event => show(fieldAt(event.target)))
  figure.addEventListener('focusout', () => show(kept))
  figure.addEventListener('keydown', event => {
    const at = rows.indexOf(event.target), to = { ArrowUp: at - 1, ArrowDown: at + 1, Home: 0, End: rows.length - 1 }[event.key]
    if (at >= 0 && (event.key === 'Enter' || event.key === ' ')) {
      event.preventDefault()
      if (!event.repeat) keep(at)
    }
    if (at < 0 || !rows[to]) return
    event.preventDefault()
    rows[at].tabIndex = -1
    rows[to].tabIndex = 0
    rows[to].focus()
  })
}
