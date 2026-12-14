(() => {
    const $ = id => document.getElementById(id);
    const filters = $('filters');
    filters?.addEventListener('click', () => {
        const panel = $('filters-panel');
        panel.hidden = !panel.hidden;
        filters.setAttribute('aria-expanded', String(!panel.hidden));
    });
    const status = $('dot');
    function updateState() {
        status.nextElementSibling.textContent = document.body.dataset.preview ? '离线演示' :
            status.classList.contains('ok') ? '服务运行中' : status.classList.contains('err') ? '服务异常' : '检查中';
    }
    new MutationObserver(updateState).observe(status,{attributes:true,attributeFilter:['class']});
    updateState();
    document.querySelectorAll('.tab').forEach(tab => {
        const sync = () => tab.setAttribute('aria-pressed',String(tab.classList.contains('active')));
        sync();
        new MutationObserver(sync).observe(tab,{attributes:true,attributeFilter:['class']});
        tab.addEventListener('click',()=>window.scrollTo(0,0));
    });
    document.querySelectorAll('.chip[onclick],.opt-card[onclick],.ttbtn[onclick]').forEach(el=>{
        el.setAttribute('role','button');
        el.tabIndex=0;
    });
    document.querySelectorAll('img:not([alt])').forEach(el=>el.alt='');
    document.addEventListener('keydown',e=>{
        if ((e.key==='Enter'||e.key===' ') && e.target.matches('[role=button],.aitem[tabindex]')) {
            e.preventDefault();
            e.target.click();
        }
        if (e.key==='Escape') {
            const open=document.querySelector('.mov.open');
            if(open) open.classList.remove('open');
            else if(filters?.getAttribute('aria-expanded')==='true') filters.click();
        }
    });
})();
