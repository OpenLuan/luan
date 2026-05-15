/* Load with Admin/Agent stylesheet and chat-engine.js in an isolated headed page. */
async function testReasoningOverflow() {
    const c = document.createElement('div');
    c.style.cssText = 'height:810px;width:1000px;overflow:auto;display:flex;flex-direction:column;gap:8px;padding:12px';
    document.body.appendChild(c);
    const nextFrame = () => new Promise(resolve => setTimeout(resolve, 20));
    const checks = [];
    function check(label, condition) {
        if (!condition) throw new Error(label);
        checks.push(label);
    }
    function build() {
        c.innerHTML = '';
        for (let i = 0; i < 30; i++) {
            const d = document.createElement('details');
            d.className = 'chat-msg chat-reasoning';
            d.open = i === 29;
            d.innerHTML = '<summary>Reasoning</summary><div class="reasoning-body markdown-body"><p>'
                + 'Thinking line<br>'.repeat(i === 29 ? 1200 : 100) + '</p></div>';
            c.appendChild(d);
        }
    }
    for (let cycle = 0; cycle < 3; cycle++) {
        build();
        chatAutoScroll(c, {force: true});
        for (let i = 0; i < 12; i++) {
            const d = c.lastElementChild, body = d.lastElementChild;
            body.innerHTML = '<p>' + 'Growing reasoning<br>'.repeat(500 + i * 20) + '</p>';
            chatChildAutoScroll(c, body);
            chatAutoScroll(c);
            await nextFrame();
            const bounds = c.getBoundingClientRect();
            const last = d.getBoundingClientRect();
            const extra = c.scrollHeight - (last.bottom - bounds.top + c.scrollTop) - 12;
            check('no blank tail ' + cycle + ':' + i, extra <= 2);
            check('last reasoning visible ' + cycle + ':' + i, last.bottom > bounds.top && last.top < bounds.bottom);
            check('nested scrolling retained ' + cycle + ':' + i, body.scrollHeight > body.clientHeight);
        }
        c.lastElementChild.open = false;
        chatAutoScroll(c, {force: true});
        await nextFrame();
        const last = c.lastElementChild.getBoundingClientRect(), bounds = c.getBoundingClientRect();
        check('collapsed history visible ' + cycle, last.bottom > bounds.top && last.top < bounds.bottom);
    }
    c.remove();
    return {passed: checks.length};
}
