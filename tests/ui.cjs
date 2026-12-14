const { chromium } = require('playwright-core');
const assert = require('node:assert/strict');
const { pathToFileURL }=require('node:url');
(async () => {
 const browser=await chromium.launch({executablePath:'/usr/bin/google-chrome',args:['--no-sandbox']});
 try {
 const page=await browser.newPage({viewport:{width:404,height:860}});
 page.setDefaultTimeout(3500);
 const errors=[];
 page.on('pageerror',e=>{errors.push(e.message);console.error(e)});
 await page.goto(pathToFileURL(process.cwd()+'/preview/index.html').href);
 await page.waitForSelector('.aitem');
 await page.screenshot({path:'preview/threads.png'});
 console.log(await page.locator('.aitem').allTextContents().then(a=>a.map(x=>x.replace(/\s+/g,' '))));
 assert.equal(await page.locator('.aitem:has-text("Play") .t-game').count(),0);
 await page.locator('.aitem[data-pkg="com.example.game"] button').click();
 await page.locator('[onclick="editAsApp()"]').click();
 await page.locator('[onclick="applyBatch()"]').click();
 await page.waitForSelector('.aitem[data-pkg="com.example.game"] .t-app');
 await page.reload();
 await page.waitForSelector('.aitem[data-pkg="com.example.game"] .t-app');
 assert.equal(await page.evaluate(()=>rawConfig.includes('UnityMain')),false);
 await page.evaluate(async()=>{
    selectedPkgs=new Set(['gr.nikolasspyr.integritycheck','com.google.ar.core']);
    openBatchModal("game");
    const t=getCachedTemplates("game")[0];
    selectTemplateOpt("game",t.id,t.name);
    await applyBatch();
 });
 await page.reload();
 await page.waitForSelector('.aitem[data-pkg="com.google.ar.core"] .t-game');
 await page.evaluate(async()=>{
    selectedPkgs=new Set(['gr.nikolasspyr.integritycheck','com.google.ar.core']);
    openBatchModal("app");await applyBatch();
 });
 await page.reload();
 await page.waitForSelector('.aitem[data-pkg="com.google.ar.core"] .t-app');
 assert.equal(await page.locator('.aitem .t-game').count(),0);
 await page.click('#tab-rules');
 await page.waitForSelector('#apiRuleList .t-app');
 assert.equal(await page.locator('#apiRuleList .t-game').count(),0);
 await page.click('a[href="frequency.html"]');
 await page.waitForSelector('#sched-container .card');
 await page.waitForTimeout(380);
 await page.screenshot({path:'preview/scheduler.png'});
 await page.click('#tab-freq');
 await page.waitForTimeout(450);
 assert.equal(await page.evaluate(()=>gpuDayEffText()),'500MHz');
 await page.screenshot({path:'preview/frequency.png'});
 await page.click('a[href="index.html"]');
 await page.waitForSelector('.aitem');
 const failure=await page.evaluate(async()=>{
    const before=rawConfig;
    const saved=window.kernelsu.exec;
    window.kernelsu.exec=cmd=>cmd.startsWith("printf ") ? Promise.resolve({errno:1}) : saved(cmd);
    selectedPkgs=new Set(['com.example.reader']);
    openBatchModal('app');
    await applyBatch();
    return [rawConfig===before,appTypeOverrideOf('com.example.reader'),confDirty];
 });
 assert.deepEqual(failure,[true,'auto',true]);
 assert.deepEqual(errors,[]);
 console.log('OK: Play labels / single and batch / reload / rule tags / navigation');
 } finally {await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1})
