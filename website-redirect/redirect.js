// silvergrain.cc is the address from before the app was called flowstate.
export default {
  fetch(request) {
    const { pathname, search } = new URL(request.url);
    return Response.redirect("https://flowstate.rocks" + pathname + search, 301);
  },
};
