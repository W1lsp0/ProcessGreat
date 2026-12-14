const {chromium}=require('playwright-core');
const {pathToFileURL}=require('node:url');
const assert=require('node:assert/strict');
(async()=>{
const browser=await chromium.launch({executablePath:'/usr/bin/google-chrome',args:['--no-sandbox']});
try {
const errors=[];
for (const [width,height,colorScheme] of [[320,640,'light'],[390,844,'dark'],[844,390,'light'],[1080,900,'light']]){
 const page=await browser.newPage({viewport:{width,height},colorScheme,reducedMotion:'reduce'});
 page.on('pageerror',e=>errors.push(e.message));
 page.setDefaultTimeout(2500);
 const check=async name=>{
 const over=await page.evaluate(()=>document.documentElement.scrollWidth-innerWidth);
 if(over>1) errors.push({width,name,over});
 };
 await page.goto(pathToFileURL(process.cwd()+'/preview/index.html').href);
 await page.waitForSelector('.aitem');
 if(width===390||width===1080) await page.screenshot({path:width===390?'preview/dark.png':'.impeccable/review/desktop.png'});
 await page.fill('#searchInput','Play');await page.waitForFunction(()=>document.querySelectorAll('.aitem').length===3);
 await page.fill('#searchInput','');await page.waitForFunction(()=>document.querySelectorAll('.aitem').length===7);
 await page.click('#filters');await page.click('.filter-sys .chip:last-child');assert.equal(await page.locator('.aitem').count(),1);
 await page.click('#filters');await page.click('#multi');await page.click('.aitem .ainf');await page.waitForSelector('#bbar-apps.show');
 await check('batch');await page.click('#multi');await page.click('.aitem .ainf');await page.waitForSelector('#singleModal.open');
 assert.match(await page.locator("#singleTypeNow").innerText(), /游戏应用（自动识别）/);
 if(width===390) await page.screenshot({path:'preview/edit.png'});
 await page.keyboard.press('Escape');
 for(const tab of ['rules','editor','info','apps']){await page.click('#tab-'+tab);await check(tab)}
 await page.click('a[href="frequency.html"]');
 for(const tab of ['apps','freq','games','custom','status']){await page.click('#tab-'+tab);await check('freq-'+tab)}
 await page.close();
}
console.log(errors);assert.deepEqual(errors,[]);
}finally{await browser.close()}
})()
