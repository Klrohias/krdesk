package com.klrotech.krdesk

import android.app.Application
import com.klrotech.krdesk.cloud.CloudModel
import kotlinx.coroutines.MainScope

class KRDeskApplication : Application() {
    internal val cloud by lazy { CloudModel(this, MainScope()) }
}
