# MacEQ

10-band system-wide equalizer สำหรับ macOS ใช้ Core Audio process tap ไม่ต้องลง virtual audio driver

- 10 แบนด์ (31 Hz – 16 kHz) ±12 dB, preamp และ limiter กันเสียงแตก
- โหมดคาราโอเกะ: ตัดเสียงที่อยู่ตรงกลางของเพลง stereo ด้วย FFT (ปรับความแรงได้ถึง 150%, หน่วงเสียงประมาณ 85 ms)
- เก็บเสียงกลองและจังหวะไว้ตอนคาราโอเกะ (เปิด-ปิดได้)\n- preset สำเร็จรูป และบันทึก preset ของตัวเองได้
- ปรับความดัง (0–200%) ปิดเสียง และเลือกไม่ให้ผ่าน EQ/คาราโอเกะ แยกรายโปรแกรมได้ ใช้ได้เมื่อเปิดใช้งาน MacEQ และจำค่าไว้ให้
- จำค่า EQ และ preamp แยกตามอุปกรณ์เสียง เช่น ลำโพงกับหูฟัง
- อยู่บน menu bar (กดไอคอนแล้วปรับความดังรายโปรแกรมและเลือก preset ได้เลย), สลับอุปกรณ์เสียงตามระบบ, เปิดเองตอน login

## ต้องมี

- macOS 14.4 ขึ้นไป
- Xcode Command Line Tools (ไม่ต้องลง Xcode)

## Build และติดตั้ง

```sh
./build.sh            # ได้ build/MacEQ.app
./build.sh install    # คัดลอกไปที่ /Applications
```

ครั้งแรกให้อนุญาต MacEQ ใน System Settings › Privacy & Security › Screen & System Audio Recording

แอปเซ็นแบบ ad-hoc ดังนั้นหลัง build ใหม่ macOS อาจขอสิทธิ์อีกครั้ง

## ทดสอบ DSP

```sh
swiftc -O -parse-as-library Sources/EQProcessor.swift Sources/VocalRemover.swift Sources/TapMixer.swift Tests/eqtest.swift -o /tmp/eqtest && /tmp/eqtest
```
