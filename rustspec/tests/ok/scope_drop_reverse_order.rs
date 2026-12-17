struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Variables are dropped at the end of their scope, last declared first.
fn main() {
    let a = D { id: 1 };
    let b = D { id: 2 };
    {
        let c = D { id: 3 };
        let d = D { id: 4 };
    }
    let e = D { id: 5 };
    println!("{}", 0);
}
