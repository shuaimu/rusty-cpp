struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn main() {
    let d = D { id: 1 };
    while false {
        let e = D { id: 2 };
    }
    for i in 3..3 {
        let e = D { id: 3 };
    }
    println!("{}", 4);
}
